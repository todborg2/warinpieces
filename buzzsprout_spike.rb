#!/usr/bin/env ruby
# frozen_string_literal: true

# Spike for issue #1: can the Buzzsprout API upload and schedule an episode?
#
#   ruby buzzsprout_spike.rb                 reads only: podcasts, episode list, RSS feed
#   ruby buzzsprout_spike.rb --go-live ID    schedules episode ID 3 minutes ahead and watches it publish
#   ruby buzzsprout_spike.rb --publish-new --title T --description D --audio PATH
#                                            creates, uploads, schedules 3 minutes ahead, watches it go live
#   ruby buzzsprout_spike.rb --write         also creates a private test episode, uploads audio,
#                                            schedules it, inspects it, then makes it private again
#
# Secrets: ~/.config/agent-secrets/buzzsprout (override with BUZZSPROUT_BUNDLE) with
# PODCAST_ID and API_TOKEN lines, and an optional RSS_FEED line. Nothing secret is printed.
# The API has no delete endpoint, so delete the test episode in the Buzzsprout web UI.
require 'optparse'
require_relative 'buzzsprout'

class BuzzsproutSpike
  AUDIO_TYPES = { '.mp3' => 'audio/mpeg', '.m4a' => 'audio/mp4' }.freeze
  HEADER_PATTERN = /rate|limit|retry|link|total|page|per/i

  def initialize(client:, io: $stdout, feed: nil, transport: Buzzsprout::Transport.new,
                 clock: -> { Time.now }, sleeper: ->(s) { sleep s })
    @client = client
    @io = io
    @feed = feed
    @transport = transport
    @clock = clock
    @sleeper = sleeper
  end

  def read_checks
    section 'Podcasts visible to this token'
    @client.podcasts.each { |p| say "  #{p['id']}  #{p['title']}" }

    section 'Episode list'
    list, res = @client.episodes
    say "  #{list.length} episodes on page 1"
    show_headers(res)
    page2, = @client.episodes(page: 2)
    same = page2.map { |e| e['id'] } == list.map { |e| e['id'] }
    say "  page 2 returned #{page2.length} episodes#{' (identical to page 1, so the list ignores ?page)' if same && !list.empty?}"
    list.first(5).each { |e| say "  #{e['id']}  #{Buzzsprout.status_of(e, now: @clock.call)}  #{e['title']}" }
    list
  end

  def write_checks(audio_path)
    now = @clock.call
    section 'Create a private episode'
    ep = @client.create_episode(title: "API spike #{now.utc.strftime('%Y-%m-%d %H:%M')} (delete me)",
                                description: 'Created by the War in Pieces API spike. Safe to delete.',
                                private: true)
    say "  id #{ep['id']}, private #{ep['private']}, status #{Buzzsprout.status_of(ep, now: now)}"

    section 'Upload audio'
    upload(ep['id'], audio_path)
    done = wait_for_duration(ep['id'])
    say "  duration #{done['duration'].inspect} after processing"

    section 'Schedule for 30 days from now'
    when_at = (now.utc + (30 * 86_400)).iso8601
    sched = @client.update_episode(ep['id'], private: false, published_at: when_at)
    say "  sent published_at #{when_at}"
    say "  API says private #{sched['private']}, published_at #{sched['published_at']}, status #{Buzzsprout.status_of(sched, now: now)}"

    section 'Is the scheduled episode distinguishable in the list?'
    list, = @client.episodes
    found = list.find { |e| e['id'] == ep['id'] }
    say found ? "  in list: private #{found['private']}, published_at #{found['published_at']}, status #{Buzzsprout.status_of(found, now: now)}" : '  NOT in the list'
    check_feed(ep['title'])

    section 'Make it private again'
    back = @client.update_episode(ep['id'], private: true)
    say "  private #{back['private']}, status #{Buzzsprout.status_of(back, now: now)}"
    say "  Delete episode #{ep['id']} in the Buzzsprout web UI. The API has no delete endpoint."
    ep['id']
  end

  # Creates a private episode with the given title and description, uploads the audio, waits for
  # processing, then schedules it a few minutes ahead and watches it go live.
  def publish_new(title:, description:, audio_path:, minutes: 3, timeout: 900)
    section 'Create a private episode and upload audio'
    ep = @client.create_episode(title: title, description: description, private: true)
    say "  id #{ep['id']}"
    upload(ep['id'], audio_path)
    say "  duration #{wait_for_duration(ep['id'])['duration']} seconds after processing"
    go_live_check(ep['id'], minutes: minutes, timeout: timeout)
    ep['id']
  end

  # Schedules an existing test episode a few minutes ahead and watches until it is published.
  # Prints one line each time the status or the feed changes, with seconds since the scheduled time.
  def go_live_check(episode_id, minutes: 3, timeout: 900, interval: 20)
    title = @client.episode(episode_id).fetch('title')
    start = @clock.call
    at = Time.at(((start.to_i + (minutes * 60)) / 60) * 60).utc
    section "Schedule episode #{episode_id} for #{at.iso8601} and watch it go live"
    @client.update_episode(episode_id, private: false, published_at: at.iso8601)
    last = nil
    loop do
      now = @clock.call
      state = [Buzzsprout.status_of(@client.episode(episode_id), now: now), in_feed?(title)]
      if state != last
        say "  T#{format('%+d', (now - at).round)}s  status #{state[0]}, in RSS feed: #{state[1].inspect}"
        last = state
      end
      return state if state[0] == 'published' && state[1] != false
      raise Buzzsprout::Error, "not live #{timeout} seconds after scheduling" if now - start > timeout

      @sleeper.call(interval)
    end
  end

  private

  def in_feed?(title)
    return nil unless @feed

    @transport.request(:get, @feed, headers: { 'User-Agent' => Buzzsprout::USER_AGENT }).body.include?(title)
  end

  def upload(episode_id, path)
    type = AUDIO_TYPES.fetch(File.extname(path).downcase) { raise Buzzsprout::Error, "unsupported audio type: #{path}" }
    up = @client.start_upload(episode_id, filename: File.basename(path), type: type, byte_size: File.size(path))
    say "  started upload (multipart #{up['multipart']})"
    @client.put_file(up.fetch('upload_url'), path)
    say '  PUT the file bytes'
    @client.complete_upload(episode_id, up.fetch('id'))
    say '  completed the upload'
  end

  def wait_for_duration(episode_id, tries: 24)
    tries.times do
      ep = @client.episode(episode_id)
      # Observed: a clip under a second ends with duration 0, not a positive number. -1 or nil means still processing.
      return ep if ep['duration'].is_a?(Integer) && ep['duration'] >= 0

      @sleeper.call(5)
    end
    raise Buzzsprout::Error, "episode #{episode_id} still has no duration after #{tries * 5} seconds"
  end

  def check_feed(title)
    return say('  (no RSS_FEED in the bundle, skipping the feed check)') unless @feed

    res = @transport.request(:get, @feed, headers: { 'User-Agent' => Buzzsprout::USER_AGENT })
    items = res.body.scan(%r{<item>}).length
    say "  RSS feed: HTTP #{res.code}, #{items} items, scheduled episode in feed: #{res.body.include?(title)}"
  end

  def show_headers(res)
    interesting = res.headers.select { |k, _| k.match?(HEADER_PATTERN) }
    say "  response headers of note: #{interesting.empty? ? 'none' : interesting.inspect}"
  end

  def section(title)
    say "\n#{title}"
  end

  def say(text)
    @io.puts text
  end
end

if $PROGRAM_NAME == __FILE__
  $stdout.sync = true
  options = { write: false, audio: File.join(__dir__, 'audio', '1.2.16.mp3') }
  OptionParser.new do |o|
    o.banner = 'Usage: buzzsprout_spike.rb [--write] [--audio PATH]'
    o.on('--write', 'create, upload, schedule and unschedule a test episode') { options[:write] = true }
    o.on('--go-live ID', Integer, 'schedule episode ID 3 minutes ahead and watch it publish') { |v| options[:go_live] = v }
    o.on('--publish-new', 'create an episode from --title, --description and --audio, schedule it 3 minutes ahead, watch it go live') { options[:publish_new] = true }
    o.on('--timeout SECONDS', Integer, 'how long to watch for the feed (default 900)') { |v| options[:timeout] = v }
    o.on('--title TEXT') { |v| options[:title] = v }
    o.on('--description TEXT') { |v| options[:description] = v }
    o.on('--audio PATH', 'audio file to upload (.mp3 or .m4a)') { |v| options[:audio] = v }
  end.parse!

  begin
    bundle = Buzzsprout::Bundle.load
    client = Buzzsprout::Client.new(token: bundle.fetch('API_TOKEN'), podcast_id: bundle.fetch('PODCAST_ID'))
    spike = BuzzsproutSpike.new(client: client, feed: (bundle.fetch('RSS_FEED') if bundle.key?('RSS_FEED')))
    spike.read_checks
    spike.write_checks(options[:audio]) if options[:write]
    spike.go_live_check(options[:go_live], timeout: options.fetch(:timeout, 900)) if options[:go_live]
    if options[:publish_new]
      spike.publish_new(title: options.fetch(:title), description: options.fetch(:description), audio_path: options[:audio],
                         timeout: options.fetch(:timeout, 900))
    end
  rescue Buzzsprout::Error => e
    warn "buzzsprout_spike: #{e.message}"
    exit 1
  end
end
