#!/usr/bin/env ruby
# frozen_string_literal: true

# seed_issues.rb: create GitHub issues from a manifest, idempotently.
# Usage: ruby seed_issues.rb [--manifest FILE] [--repo OWNER/NAME] [--create]
#                           [--max N] [--min-pause SECONDS] [--max-pause SECONDS] [--no-comments] [--labels]
#
# With --labels it first creates the labels it needs (epic, task, spike,
# decision, extra, roadmap, post-mvp and one per epic) and puts them on each
# issue. That needs write access, so use it on a fork the account owns.
#
# Without --create it is a dry run: it reads the repo's existing issues and
# prints every issue it would create, with estimated numbers, and writes
# nothing. With --create it opens the issues and then edits each epic and the
# umbrella issue to add a task list linking its children.
#
# Every write (create, edit or comment) counts against a per-run limit of
# --max. Before each write after the first, the script sleeps a random
# fractional number of seconds between --min-pause and --max-pause and prints the delay
# first. After every write it waits 2 to 8 seconds and reads the issue back
# with no credentials. If the issue is not visible after two looks it stops
# with exit status 2, because that is what a suspended account looks like.
# The manifest may list keys under `order:` to set the creation order. An epic
# or the umbrella is edited as soon as every issue it lists exists. There is
# no sleep after the last write. When the limit is reached it
# stops and says so. An issue whose title already exists is not created again,
# so a re-run only fills in what is missing. Issue bodies may refer to other
# manifest entries as {{key}}, which becomes #NUMBER once that issue exists.
#
# It uses only what a public contributor can do: open issues, comment, and
# edit its own issues. Labels, native sub-issue links, assignees and closing
# issues need write access, so they are printed as a to-do list at the end.

require 'json'
require 'net/http'
require 'open3'
require 'optparse'
require 'yaml'

module SeedIssues
  DEFAULT_REPO = 'hugesuccessllc/warinpieces'
  DEFAULT_MANIFEST = 'issue-manifest.yml'
  PENDING = '(link pending)'
  REF = /\{\{(\w+)\}\}/
  MIN_PAUSE = 120.0
  MAX_PAUSE = 600.0
  VERIFY_MIN = 2.0
  VERIFY_MAX = 8.0
  MAX_WRITES = 10

  Item = Struct.new(:key, :kind, :title, :body, :children, :labels, keyword_init: true)

  module_function

  def load_manifest(path)
    YAML.safe_load_file(path)
  end

  # Items in creation order: the first-flagged spike, the epics, the tasks,
  # the decisions, the extras, then the umbrella.
  def items(manifest)
    spike = nil
    tasks = []
    epics = manifest.fetch('epics').map do |epic|
      area = epic_label(epic.fetch('title'))
      children = epic.fetch('tasks').map do |task|
        labels = [task['first'] ? 'spike' : 'task', area].compact
        item = Item.new(key: task.fetch('key'), kind: :task, title: task.fetch('title'), body: task.fetch('body'),
                        labels: labels)
        task['first'] ? spike = item : tasks << item
        item.key
      end
      Item.new(key: epic.fetch('key'), kind: :epic, title: epic.fetch('title'), body: epic.fetch('body'),
               children: children, labels: ['epic', area].compact)
    end

    decisions = simple_items(manifest.fetch('decisions'), :decision)
    extras = simple_items(manifest.fetch('extras'), :extra)
    umbrella = manifest.fetch('umbrella')
    umbrella_item = Item.new(key: umbrella.fetch('key'), kind: :umbrella, title: umbrella.fetch('title'),
                             body: umbrella.fetch('body'), children: epics.map(&:key), labels: ['roadmap'])

    default = [spike].compact + epics + tasks + decisions + extras + [umbrella_item]
    listed = manifest.fetch('order', []).filter_map { |key| default.find { |i| i.key == key } }.uniq
    listed + (default - listed)
  end

  # Problems with the optional top-level `order` list of keys.
  def validate_order(manifest, items)
    order = manifest.fetch('order', [])
    keys = items.map(&:key)
    problems = order.reject { |k| keys.include?(k) }.map { |k| "order lists unknown key #{k}" }
    order.group_by { |k| k }.select { |_, v| v.size > 1 }.each_key { |k| problems << "order lists #{k} twice" }
    problems
  end

  def simple_items(list, kind)
    list.map do |e|
      labels = [kind.to_s]
      labels << 'post-mvp' if e.fetch('title').start_with?('[Post-MVP]')
      Item.new(key: e.fetch('key'), kind: kind, title: e.fetch('title'), body: e.fetch('body'), labels: labels)
    end
  end

  # "[Epic 3] Metadata generation" becomes "epic-3".
  def epic_label(title)
    (match = title.match(/\A\[Epic (\d+)\]/)) ? "epic-#{match[1]}" : nil
  end

  LABEL_COLORS = {
    'epic' => '5319e7', 'task' => '0e8a16', 'spike' => 'd93f0b', 'decision' => 'fbca04',
    'extra' => 'c5def5', 'roadmap' => '1d76db', 'post-mvp' => 'bfd4f2'
  }.freeze
  AREA_COLORS = %w[0052cc 006b75 b60205 e99695 5319e7 0e8a16 7057ff].freeze

  def label_color(name)
    LABEL_COLORS.fetch(name) { AREA_COLORS[name[/\d+/].to_i % AREA_COLORS.size] }
  end

  # Returns a list of problems, empty when the manifest is consistent.
  def validate(items)
    problems = []
    keys = items.map(&:key)
    (keys.group_by { |k| k }.select { |_, v| v.size > 1 }.keys).each { |k| problems << "duplicate key: #{k}" }
    titles = items.map(&:title)
    (titles.group_by { |t| t }.select { |_, v| v.size > 1 }.keys).each { |t| problems << "duplicate title: #{t}" }

    items.each do |item|
      problems << "blank title: #{item.key}" if item.title.to_s.strip.empty?
      problems << "blank body: #{item.key}" if item.body.to_s.strip.empty?
      item.body.to_s.scan(REF).flatten.each do |ref|
        problems << "#{item.key} refers to unknown key #{ref}" unless keys.include?(ref)
      end
    end
    problems
  end

  def resolve(text, numbers)
    text.gsub(REF) { numbers[Regexp.last_match(1)] ? "##{numbers[Regexp.last_match(1)]}" : PENDING }
  end

  def children_list(item, by_key, numbers)
    return '' unless item.children

    heading = item.kind == :umbrella ? '## Epics' : '## Tasks'
    lines = item.children.map do |key|
      child = by_key.fetch(key)
      number = numbers[key]
      "- [ ] #{number ? "##{number}" : PENDING} #{child.title}"
    end
    "\n\n#{heading}\n#{lines.join("\n")}"
  end

  def final_body(item, by_key, numbers)
    resolve(item.body.rstrip, numbers) + children_list(item, by_key, numbers)
  end

  class GhError < StandardError; end

  # Counts the writes a run may still make. take returns false once the limit
  # is spent and remembers that it refused something.
  class Budget
    attr_reader :limit

    def initialize(limit)
      @limit = limit
      @used = 0
      @refused = false
    end

    def take
      if @used >= @limit
        @refused = true
        return false
      end

      @used += 1
      true
    end

    def refused? = @refused
  end

  # Waits a random fractional number of seconds before every write except the
  # first, and says how long first. The sleeper and random source can be
  # replaced in specs.
  class Pacer
    def initialize(out, min:, max:, limit:, rng: Random.new, sleeper: Kernel.method(:sleep))
      @out = out
      @min = min
      @max = max
      @limit = limit
      @rng = rng
      @sleeper = sleeper
      @writes = 0
    end

    def before_write
      if @writes.positive?
        delay = @rng.rand(@min.to_f..@max.to_f)
        resume = (Time.now + delay).strftime('%H:%M:%S')
        @out.puts "[.] #{@writes} of at most #{@limit} writes done. Next write in #{format('%.1f', delay)}s, at about #{resume}"
        @out.flush
        @sleeper.call(delay)
      end
      @writes += 1
    end
  end

  class Suspected < StandardError; end

  # After every write, waits a random few seconds and then looks for the issue
  # the way an anonymous visitor would. A suspended account's issues are hidden
  # from everyone else, so a 404 here means stop. It looks twice before it
  # gives up, in case the first read raced the write.
  class Verifier
    def initialize(out, client, min: VERIFY_MIN, max: VERIFY_MAX, rng: Random.new, sleeper: Kernel.method(:sleep))
      @out = out
      @client = client
      @min = min
      @max = max
      @rng = rng
      @sleeper = sleeper
    end

    # A short random wait, for small writes such as creating a label.
    def pause
      @sleeper.call(@rng.rand(@min..@max))
    end

    def check(number, expect: nil)
      2.times do |attempt|
        delay = @rng.rand(@min..@max)
        @out.puts "[?] Checking ##{number} as an anonymous reader in #{format('%.1f', delay)}s" if attempt.zero?
        @out.puts "[?] Not visible yet. Looking again in #{format('%.1f', delay)}s" if attempt.positive?
        @out.flush
        @sleeper.call(delay)
        @client.account_active!
        found = @client.public_issue(number)
        return report(number, found, expect) if found
      end
      raise Suspected, "Issue ##{number} is not visible to anonymous readers. The account may be suspended. Stopping."
    end

    private

    def report(number, found, expect)
      if expect && found['body'].to_s.gsub("\r\n", "\n").strip != expect.strip
        @out.puts "[!] ##{number} is visible but its body differs from what was sent"
      else
        @out.puts "[ok] ##{number} is visible"
      end
      @out.flush
    end
  end

  # Thin wrapper around `gh api`. Arguments are passed as an array, so nothing
  # goes through a shell.
  class Client
    def initialize(repo)
      @repo = repo
    end

    def issues
      out = gh('api', '--paginate', "repos/#{@repo}/issues?state=all&per_page=100",
               '--jq', '.[] | {number, title, body, pr: (.pull_request != null)}')
      out.lines.map { |line| JSON.parse(line) }
    end

    def create(title, body, labels = [])
      args = ['-f', "title=#{title}", '-f', "body=#{body}"] + labels.flat_map { |l| ['-f', "labels[]=#{l}"] }
      JSON.parse(gh('api', '-X', 'POST', "repos/#{@repo}/issues", *args)).fetch('number')
    end

    def label_names
      gh('api', '--paginate', "repos/#{@repo}/labels?per_page=100", '--jq', '.[].name').lines.map(&:strip)
    end

    def create_label(name, color)
      gh('api', '-X', 'POST', "repos/#{@repo}/labels", '-f', "name=#{name}", '-f', "color=#{color}")
    end

    def update(number, body)
      gh('api', '-X', 'PATCH', "repos/#{@repo}/issues/#{number}", '-f', "body=#{body}")
    end

    def comment_bodies(number)
      out = gh('api', '--paginate', "repos/#{@repo}/issues/#{number}/comments", '--jq', '.[] | .body | @json')
      out.lines.map { |line| JSON.parse(line) }
    end

    def comment(number, body)
      gh('api', '-X', 'POST', "repos/#{@repo}/issues/#{number}/comments", '-f', "body=#{body}")
    end

    # Reads one issue with no credentials, so it sees what the public sees.
    # Returns the parsed issue, or nil on a 404.
    def public_issue(number)
      uri = URI("https://api.github.com/repos/#{@repo}/issues/#{number}")
      request = Net::HTTP::Get.new(uri, 'Accept' => 'application/vnd.github+json', 'User-Agent' => 'seed_issues.rb')
      response = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 10, read_timeout: 20) do |http|
        http.request(request)
      end
      case response.code
      when '200' then JSON.parse(response.body)
      when '404', '410' then nil
      else raise GhError, "anonymous read of ##{number} returned #{response.code}, so it could not be checked"
      end
    end

    # Raises Suspected if GitHub says the logged-in account is suspended.
    def account_active!
      gh('api', 'user')
    rescue GhError => e
      raise Suspected, "GitHub reports the account is suspended: #{e.message}" if e.message.match?(/suspended/i)

      raise
    end

    private

    def gh(*args)
      out, err, status = Open3.capture3('gh', *args)
      raise GhError, "gh #{args.first(3).join(' ')} failed: #{err.strip}" unless status.success?

      out
    end
  end

  def run(manifest_path:, repo:, create:, out: $stdout, client: Client.new(repo), limit: MAX_WRITES,
          min_pause: MIN_PAUSE, max_pause: MAX_PAUSE, pacer: nil, verifier: nil, comments: true,
          labels: false)
    manifest = load_manifest(manifest_path)
    all = items(manifest)
    problems = validate(all) + validate_order(manifest, all)
    unless problems.empty?
      problems.each { |p| out.puts "[!] #{p}" }
      return false
    end

    by_key = all.to_h { |i| [i.key, i] }
    existing = client.issues
    # Issues and pull requests share one number sequence, so both count toward
    # the estimate, but only issues can match a title.
    by_title = existing.reject { |i| i['pr'] }.to_h { |i| [i['title'], i] }
    next_number = (existing.map { |i| i['number'] }.max || 0) + 1
    numbers = {}
    created = []
    budget = Budget.new(limit)
    pacer ||= Pacer.new(out, min: min_pause, max: max_pause, limit: limit)
    verifier ||= Verifier.new(out, client)
    sent_bodies = {}

    out.puts(create ? "[*] Creating issues in #{repo}" : "[*] Dry run for #{repo}. Nothing is written. Numbers are estimates.")

    ensure_labels(all, client, out, verifier) if create && labels

    # An item can be given its final body once every issue it refers to or
    # lists exists. Editing it right then keeps epics complete as the run goes.
    ready = ->(item) { (item.body.scan(REF).flatten + (item.children || [])).all? { |k| numbers[k] } }
    edit_stale = lambda do |only_ready|
      all.each do |item|
        number = numbers[item.key]
        next unless number
        next if only_ready && !ready.call(item)

        wanted = final_body(item, by_key, numbers)
        current = sent_bodies[item.key] || by_title.dig(item.title, 'body').to_s
        next if current.strip == wanted.strip
        return false unless budget.take

        pacer.before_write
        begin
          client.update(number, wanted)
          sent_bodies[item.key] = wanted
          out.puts "[~] Updated ##{number} with resolved links"
          verifier.check(number, expect: wanted)
        rescue GhError => e
          out.puts "[!] Could not update ##{number}: #{e.message}"
        end
      end
      true
    end

    all.each do |item|
      if (found = by_title[item.title])
        numbers[item.key] = found['number']
        out.puts "[=] #{item.title} already exists as ##{found['number']}"
        next
      end

      if create
        break unless budget.take

        pacer.before_write
        sent_bodies[item.key] = resolve(item.body.rstrip, numbers)
        number = client.create(item.title, sent_bodies[item.key], labels ? item.labels : [])
        numbers[item.key] = number
        created << item
        out.puts "[+] ##{number} #{item.title}"
        verifier.check(number, expect: sent_bodies[item.key])
        break unless edit_stale.call(true)
      else
        number = next_number
        next_number += 1
        numbers[item.key] = number
        created << item
        out.puts "[+] ##{number} #{item.title}"
      end
    end

    if create
      edit_stale.call(false)
    else
      all.each do |item|
        out.puts "\n----- ##{numbers[item.key]} #{item.title}\n#{final_body(item, by_key, numbers)}"
      end
    end

    post_comments(manifest.fetch('comments', []), client, create, out, pacer, numbers, budget, verifier) if comments
    print_human_todo(manifest.fetch('human_todo', []), out)
    out.puts "\n[-] Write limit of #{limit} reached. Run it again to continue." if budget.refused?
    out.puts "\n[*] #{created.size} issue(s) #{create ? 'created' : 'would be created'}, #{all.size - created.size} already existed"
    true
  end

  # Creates the labels the items use that the repo does not have yet, with a
  # short random wait after each. Labels need write access, so this is only for
  # a repo the account owns, such as a fork.
  def ensure_labels(all, client, out, verifier)
    client.account_active!
    have = client.label_names
    (all.flat_map(&:labels).uniq - have).sort.each do |name|
      client.create_label(name, label_color(name))
      out.puts "[+] Label #{name}"
      verifier.pause
    end
  end

  def post_comments(comments, client, create, out, pacer, numbers, budget, verifier)
    comments.each do |entry|
      number = entry.fetch('issue')
      body = resolve(entry.fetch('body').rstrip, numbers)
      if create
        if client.comment_bodies(number).include?(body)
          out.puts "[=] Comment already on ##{number}"
        elsif budget.take
          pacer.before_write
          client.comment(number, body)
          out.puts "[+] Commented on ##{number}"
          verifier.check(number)
        end
      else
        out.puts "\n----- would comment on ##{number}\n#{body}"
      end
    end
  end

  def print_human_todo(todo, out)
    return if todo.empty?

    out.puts "\n[*] Only the repo owner can do these:"
    todo.each { |line| out.puts "    - #{line}" }
  end
end

if __FILE__ == $PROGRAM_NAME
  manifest = SeedIssues::DEFAULT_MANIFEST
  repo = SeedIssues::DEFAULT_REPO
  create = false
  limit = SeedIssues::MAX_WRITES
  min_pause = SeedIssues::MIN_PAUSE
  max_pause = SeedIssues::MAX_PAUSE
  comments = true
  labels = false

  OptionParser.new do |opts|
    opts.banner = 'Usage: ruby seed_issues.rb [--manifest FILE] [--repo OWNER/NAME] [--create]
                                      [--max N] [--min-pause SECONDS] [--max-pause SECONDS] [--no-comments] [--labels]'
    opts.on('--manifest FILE', "Manifest to read (default #{SeedIssues::DEFAULT_MANIFEST})") { |f| manifest = f }
    opts.on('--repo OWNER/NAME', "Repository (default #{SeedIssues::DEFAULT_REPO})") { |r| repo = r }
    opts.on('--create', 'Create the issues. Without it, only print what would happen') { create = true }
    opts.on('--max N', Integer, "Most writes per run (default #{SeedIssues::MAX_WRITES})") { |n| limit = n }
    opts.on('--min-pause SECONDS', Float, "Shortest sleep between writes (default #{SeedIssues::MIN_PAUSE.to_i})") { |p| min_pause = p }
    opts.on('--max-pause SECONDS', Float, "Longest sleep between writes (default #{SeedIssues::MAX_PAUSE.to_i})") { |p| max_pause = p }
    opts.on('--labels', 'Create labels (kind and epic) and put them on each issue. Needs write access to the repo') { labels = true }
    opts.on('--no-comments', 'Skip the comments on existing issues (their numbers differ on a fork)') { comments = false }
  end.parse!

  abort "No such manifest: #{manifest}" unless File.exist?(manifest)
  abort '--max must be at least 1' if limit < 1
  abort '--min-pause must not be negative' if min_pause.negative?
  abort '--max-pause must be at least --min-pause' if max_pause < min_pause
  $stdout.sync = true

  begin
    exit(SeedIssues.run(manifest_path: manifest, repo: repo, create: create, limit: limit,
                                  min_pause: min_pause, max_pause: max_pause, comments: comments,
                                  labels: labels) ? 0 : 1)
  rescue SeedIssues::Suspected => e
    warn "[!!] #{e.message}"
    exit 2
  rescue SeedIssues::GhError => e
    abort e.message
  end
end
