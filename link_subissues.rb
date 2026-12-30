#!/usr/bin/env ruby
# frozen_string_literal: true

# Links GitHub issues to their parents as native sub-issues, using the task lists that
# seed_issues.rb wrote into the epic and roadmap issue bodies.
#
#   ruby link_subissues.rb --repo todborg2/warinpieces            dry run, prints the plan only
#   ruby link_subissues.rb --repo todborg2/warinpieces --apply    makes the links
#   ... --apply --wait-for-seed 61    first waits until 61 issues exist and seeding has stopped (exit 3 if it stopped early)
#
# A parent is an issue with one of the --parent-labels (default: epic and roadmap). Its children are
# the lines of the form "- [ ] #N" in its body. Each write waits a random time first, then the script
# reads the result back as an anonymous visitor, because a suspended account's issues are hidden from
# everyone else. Exit status 2 means the account may be suspended. Do not run it again until that is
# resolved. Writes are limited per run by --max. Links that already exist are skipped.
require 'json'
require 'net/http'
require 'optparse'
require_relative 'seed_issues'

module LinkSubissues
  TASK = /^\s*[-*] \[[ xX]\] #(\d+)\b/
  DEFAULT_LABELS = %w[epic roadmap].freeze

  Link = Struct.new(:parent, :child, :child_id, keyword_init: true)

  module_function

  # Returns [links to make, [skipped child, parent, reason] rows].
  def plan(issues, parent_labels: DEFAULT_LABELS)
    by_number = issues.reject { |i| i['pr'] }.to_h { |i| [i['number'], i] }
    links = []
    skipped = []
    claimed = {}
    by_number.values.sort_by { |i| i['number'] }.each do |parent|
      next if (parent['labels'] & parent_labels).empty?

      parent['body'].to_s.scan(TASK).flatten.map(&:to_i).uniq.each do |n|
        child = by_number[n]
        reason = skip_reason(parent, child, n, claimed)
        if reason
          skipped << [n, parent['number'], reason]
        else
          claimed[n] = parent['number']
          links << Link.new(parent: parent['number'], child: n, child_id: child['id'])
        end
      end
    end
    [links, skipped]
  end

  def skip_reason(parent, child, number, claimed)
    return 'no such issue' unless child
    return 'is its own parent' if number == parent['number']
    return 'already linked' if child['parent_number'] == parent['number']
    return "already a sub-issue of ##{child['parent_number']}" if child['parent_number']
    return "also listed under ##{claimed[number]}" if claimed[number]

    nil
  end

  # Sub-issue calls on top of the seeding client.
  class Client < SeedIssues::Client
    def link_issues
      out = gh('api', '--paginate', "repos/#{@repo}/issues?state=all&per_page=100", '--jq',
               '.[] | {number, id, title, body, pr: (.pull_request != null), labels: [.labels[].name], ' \
               'parent_number: (.parent_issue_url // "" | capture("/issues/(?<n>[0-9]+)$").n // null | if . then tonumber else null end)}')
      out.lines.map { |line| JSON.parse(line) }
    end

    # child_id is the numeric database id, not the issue number.
    def link(parent_number, child_id)
      gh('api', '-X', 'POST', "repos/#{@repo}/issues/#{parent_number}/sub_issues", '-F', "sub_issue_id=#{child_id}")
    end

    # Reads the parent's sub-issues with no credentials, so it sees what the public sees.
    def public_sub_issue_numbers(parent_number)
      uri = URI("https://api.github.com/repos/#{@repo}/issues/#{parent_number}/sub_issues?per_page=100")
      request = Net::HTTP::Get.new(uri, 'Accept' => 'application/vnd.github+json', 'User-Agent' => 'link_subissues.rb')
      response = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 10, read_timeout: 20) do |http|
        http.request(request)
      end
      case response.code
      when '200' then JSON.parse(response.body).map { |i| i['number'] }
      when '404', '410' then []
      else raise SeedIssues::GhError, "anonymous read of ##{parent_number}'s sub-issues returned #{response.code}"
      end
    end
  end

  # Like the seeding verifier, but looks for the child in the parent's public sub-issue list.
  class Verifier < SeedIssues::Verifier
    def check(parent, child)
      2.times do |attempt|
        delay = @rng.rand(@min..@max)
        @out.puts "[?] Checking ##{parent} lists ##{child} as an anonymous reader in #{format('%.1f', delay)}s" if attempt.zero?
        @out.puts "[?] Not listed yet. Looking again in #{format('%.1f', delay)}s" if attempt.positive?
        @out.flush
        @sleeper.call(delay)
        @client.account_active!
        if @client.public_sub_issue_numbers(parent).include?(child)
          @out.puts "[ok] ##{child} is a visible sub-issue of ##{parent}"
          @out.flush
          return true
        end
      end
      raise SeedIssues::Suspected, "##{child} is not a visible sub-issue of ##{parent}. The account may be suspended. Stopping."
    end
  end

  Waited = Struct.new(:status, :message)

  # Blocks until seeding has finished cleanly, so the task lists in the parent bodies are final.
  # Returns Waited with status :ready or :gave_up (seeding stopped early or took too long), or raises
  # Suspected. Ready needs all of: the expected number of issues exist, no seeding process is running,
  # and no parent body still says "(link pending)".
  def wait_for_seed(client:, expected:, out: $stdout, poll: 120, timeout: 43_200, sleeper: Kernel.method(:sleep),
                    seeding: -> { system('pgrep', '-f', 'ruby seed_issues.rb', out: File::NULL) },
                    parent_labels: DEFAULT_LABELS, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
    started = clock.call
    loop do
      client.account_active!
      issues = client.link_issues.reject { |i| i['pr'] }
      running = seeding.call
      pending = issues.any? { |i| (i['labels'] & parent_labels).any? && i['body'].to_s.include?(SeedIssues::PENDING) }
      out.puts "[.] #{issues.length} of #{expected} issues, seeding #{running ? 'running' : 'stopped'}, pending links #{pending ? 'yes' : 'no'}"
      out.flush
      return Waited.new(:ready, 'seeding is complete') if issues.length >= expected && !running && !pending

      if !running
        return Waited.new(:gave_up, "seeding is not running but #{issues.length} of #{expected} issues exist and pending links are #{pending ? 'still present' : 'gone'}")
      end
      return Waited.new(:gave_up, "gave up after #{timeout} seconds") if clock.call - started > timeout

      sleeper.call(poll)
    end
  end

  def run(repo:, apply:, out: $stdout, client: Client.new(repo), limit: SeedIssues::MAX_WRITES,
          min_pause: SeedIssues::MIN_PAUSE, max_pause: SeedIssues::MAX_PAUSE, parent_labels: DEFAULT_LABELS,
          rng: Random.new, sleeper: Kernel.method(:sleep))
    links, skipped = plan(client.link_issues, parent_labels: parent_labels)
    out.puts "[*] #{apply ? 'Linking' : 'Dry run for'} #{repo}. #{links.length} links to make, #{skipped.length} skipped."
    skipped.each { |child, parent, why| out.puts "[-] ##{child} under ##{parent}: #{why}" }
    links.each { |l| out.puts "[+] ##{l.child} under ##{l.parent}" }
    return true unless apply

    pacer = SeedIssues::Pacer.new(out, min: min_pause, max: max_pause, limit: limit, rng: rng, sleeper: sleeper)
    verifier = Verifier.new(out, client, rng: rng, sleeper: sleeper)
    links.first(limit).each do |l|
      pacer.before_write
      client.link(l.parent, l.child_id)
      out.puts "[*] Linked ##{l.child} under ##{l.parent}"
      verifier.check(l.parent, l.child)
    end
    remaining = links.length - limit
    out.puts "[.] Stopped at the limit of #{limit}. #{remaining} links remain. Run again to continue." if remaining.positive?
    remaining <= 0
  end
end

if __FILE__ == $PROGRAM_NAME
  repo = SeedIssues::DEFAULT_REPO
  apply = false
  limit = SeedIssues::MAX_WRITES
  min_pause = SeedIssues::MIN_PAUSE
  max_pause = SeedIssues::MAX_PAUSE
  labels = LinkSubissues::DEFAULT_LABELS
  wait_for = nil

  OptionParser.new do |opts|
    opts.banner = 'Usage: ruby link_subissues.rb [--repo OWNER/NAME] [--apply] [--max N] [--min-pause S] [--max-pause S] [--parent-labels a,b]'
    opts.on('--repo OWNER/NAME', "Repository (default #{SeedIssues::DEFAULT_REPO})") { |r| repo = r }
    opts.on('--apply', 'Make the links. Without it, only print the plan') { apply = true }
    opts.on('--max N', Integer, "Most links per run (default #{SeedIssues::MAX_WRITES})") { |n| limit = n }
    opts.on('--min-pause SECONDS', Float, "Shortest sleep between writes (default #{SeedIssues::MIN_PAUSE.to_i})") { |p| min_pause = p }
    opts.on('--max-pause SECONDS', Float, "Longest sleep between writes (default #{SeedIssues::MAX_PAUSE.to_i})") { |p| max_pause = p }
    opts.on('--wait-for-seed COUNT', Integer, 'First wait until COUNT issues exist and seeding has stopped cleanly') { |n| wait_for = n }
    opts.on('--parent-labels LIST', Array, "Labels that mark a parent (default #{labels.join(',')})") { |l| labels = l }
  end.parse!

  abort '--max must be at least 1' if limit < 1
  abort '--min-pause must not be negative' if min_pause.negative?
  abort '--max-pause must be at least --min-pause' if max_pause < min_pause
  $stdout.sync = true

  begin
    if wait_for
      waited = LinkSubissues.wait_for_seed(client: LinkSubissues::Client.new(repo), expected: wait_for, parent_labels: labels)
      puts "[*] #{waited.message}"
      exit 3 unless waited.status == :ready
    end
    exit(LinkSubissues.run(repo: repo, apply: apply, limit: limit, min_pause: min_pause, max_pause: max_pause,
                           parent_labels: labels) ? 0 : 1)
  rescue SeedIssues::Suspected => e
    warn "[!!] #{e.message}"
    exit 2
  rescue SeedIssues::GhError => e
    abort e.message
  end
end
