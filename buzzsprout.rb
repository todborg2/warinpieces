# frozen_string_literal: true

# Minimal Buzzsprout API client for the War in Pieces automation spike (issue #1).
# Standard library only. Docs: https://github.com/Buzzsprout/buzzsprout-api
#
# Secrets come from a bundle file written by send-secret.sh, one KEY=value per line.
# Values are never printed: Bundle#inspect lists key names only, and errors redact the token.
require 'json'
require 'net/http'
require 'time'
require 'uri'

module Buzzsprout
  USER_AGENT = 'WarInPiecesSpike/0.1 (podcast automation spike)'
  BASE = 'https://www.buzzsprout.com'
  DEFAULT_BUNDLE = File.join(Dir.home, '.config', 'agent-secrets', 'buzzsprout')

  class Error < StandardError; end

  # A parsed secret bundle. Lines that are not KEY=value are ignored.
  class Bundle
    LINE = /\A([A-Z][A-Z0-9_]*)=(.*)\z/

    def self.load(path = ENV.fetch('BUZZSPROUT_BUNDLE', DEFAULT_BUNDLE))
      raise Error, "no secret bundle at #{path}" unless File.file?(path)

      new(File.readlines(path, chomp: true).filter_map { |l| l.match(LINE)&.captures }.to_h)
    end

    def initialize(values)
      @values = values.freeze
    end

    def fetch(key)
      @values.fetch(key) { raise Error, "bundle has no #{key} line" }
    end

    def key?(key)
      @values.key?(key)
    end

    def keys
      @values.keys
    end

    def inspect
      "#<Buzzsprout::Bundle keys=#{keys.inspect}>"
    end
    alias to_s inspect
  end

  Response = Struct.new(:code, :headers, :body)

  # Real HTTP. Tests replace this with a fake that has the same #request.
  class Transport
    def request(method, url, headers: {}, body: nil, body_file: nil)
      uri = URI(url)
      klass = Net::HTTP.const_get(method.to_s.capitalize)
      req = klass.new(uri)
      headers.each { |k, v| req[k] = v }
      if body_file
        req.content_length = File.size(body_file)
        File.open(body_file, 'rb') do |file|
          req.body_stream = file
          return perform(uri, req)
        end
      end
      req.body = body if body
      perform(uri, req)
    end

    private

    def perform(uri, req)
      res = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https',
                                                open_timeout: 15, read_timeout: 60) { |http| http.request(req) }
      Response.new(res.code.to_i, res.each_header.to_h, res.body.to_s)
    end
  end

  class Client
    RETRIES = 3
    # Buzzsprout documents 60 requests per minute per endpoint group. One request every 2 seconds
    # is 30 per minute, half of that, which is polite and plenty for a few calls per episode.
    MIN_INTERVAL = 2.0

    def initialize(token:, podcast_id:, transport: Transport.new, sleeper: ->(s) { sleep s },
                   min_interval: MIN_INTERVAL, monotonic: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
      @token = token
      @podcast_id = podcast_id
      @transport = transport
      @sleeper = sleeper
      @min_interval = min_interval
      @monotonic = monotonic
      @last_request_at = nil
    end

    def podcasts
      json(:get, '/api/podcasts')
    end

    def episodes(page: nil)
      json(:get, "/api/#{@podcast_id}/episodes#{"?page=#{page}" if page}", full: true)
    end

    def episode(id)
      json(:get, "/api/#{@podcast_id}/episodes/#{id}")
    end

    def create_episode(fields)
      json(:post, "/api/#{@podcast_id}/episodes", body: fields)
    end

    def update_episode(id, fields)
      json(:patch, "/api/#{@podcast_id}/episodes/#{id}", body: fields)
    end

    def start_upload(episode_id, filename:, type:, byte_size:)
      json(:post, "/api/#{@podcast_id}/episodes/#{episode_id}/uploads",
           body: { filename: filename, type: type, byte_size: byte_size }).fetch('upload')
    end

    # The upload URL is not a Buzzsprout URL, so no Authorization header goes with it.
    def put_file(url, path)
      res = @transport.request(:put, url, body_file: path, headers: { 'User-Agent' => USER_AGENT })
      raise Error, "upload PUT failed with #{res.code}" unless (200..299).cover?(res.code)

      res
    end

    def complete_upload(episode_id, upload_id)
      id = URI.encode_www_form_component(upload_id)
      json(:post, "/api/#{@podcast_id}/episodes/#{episode_id}/uploads/#{id}/complete")
    end

    private

    # Returns the parsed body, or with full: true a [parsed body, response] pair.
    def json(method, path, body: nil, full: false)
      res = with_retries { send_request(method, path, body) }
      parsed = res.body.to_s.empty? ? nil : JSON.parse(res.body)
      full ? [parsed, res] : parsed
    rescue JSON::ParserError
      raise Error, "#{method.to_s.upcase} #{path} returned non-JSON (#{res.code})"
    end

    def send_request(method, path, body)
      headers = {
        'Authorization' => "Token token=#{@token}",
        'User-Agent' => USER_AGENT,
        'Accept' => 'application/json'
      }
      if body
        headers['Content-Type'] = 'application/json; charset=utf-8'
        body = JSON.generate(body)
      end
      throttle
      @transport.request(method, BASE + path, headers: headers, body: body)
    end

    # Waits so that Buzzsprout API requests start at least @min_interval seconds apart.
    def throttle
      now = @monotonic.call
      if @last_request_at
        wait = @min_interval - (now - @last_request_at)
        if wait.positive?
          @sleeper.call(wait)
          now += wait
        end
      end
      @last_request_at = now
    end

    def with_retries
      attempt = 0
      loop do
        res = yield
        return res if (200..299).cover?(res.code)

        retryable = res.code == 429 || res.code >= 500
        raise Error, failure(res) unless retryable && attempt < RETRIES

        attempt += 1
        @sleeper.call(2**attempt * 5)
      end
    end

    def failure(res)
      "HTTP #{res.code}: #{res.body.to_s[0, 300].gsub(@token, '[token]')}"
    end
  end

  # draft, scheduled or published, inferred from private and published_at.
  def self.status_of(episode, now: Time.now)
    return 'draft' if episode['private']

    Time.parse(episode.fetch('published_at')) > now ? 'scheduled' : 'published'
  end
end
