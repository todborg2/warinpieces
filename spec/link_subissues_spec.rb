require 'stringio'
require_relative '../link_subissues'

RSpec.describe LinkSubissues do
  def issue(number, labels: [], body: '', parent: nil, pr: false)
    { 'number' => number, 'id' => number * 1000, 'title' => "T#{number}", 'body' => body,
      'pr' => pr, 'labels' => labels, 'parent_number' => parent }
  end

  let(:epic_body) { "Intro\n\n- [ ] #2 first\n- [x] #3 second\n  * [ ] #4 indented\nRelated: #5\n" }

  describe '.plan' do
    it 'links the task list items of a labeled parent, using database ids' do
      links, skipped = described_class.plan([issue(1, labels: ['epic'], body: epic_body), issue(2), issue(3), issue(4), issue(5)])
      expect(links.map { |l| [l.parent, l.child, l.child_id] }).to eq [[1, 2, 2000], [1, 3, 3000], [1, 4, 4000]]
      expect(skipped).to be_empty
    end

    it 'ignores lines that are not task list items' do
      links, = described_class.plan([issue(1, labels: ['epic'], body: "See #2\n- #3\n- [ ] no ref\n"), issue(2), issue(3)])
      expect(links).to be_empty
    end

    it 'ignores parents without a parent label' do
      links, = described_class.plan([issue(1, labels: ['task'], body: '- [ ] #2'), issue(2)])
      expect(links).to be_empty
    end

    it 'honors custom parent labels' do
      links, = described_class.plan([issue(1, labels: ['roadmap'], body: '- [ ] #2'), issue(2)], parent_labels: ['roadmap'])
      expect(links.length).to eq 1
    end

    it 'skips pull requests as parents and children' do
      links, skipped = described_class.plan([issue(1, labels: ['epic'], body: '- [ ] #2', pr: true), issue(2)])
      expect(links).to be_empty
      expect(skipped).to be_empty
      links, skipped = described_class.plan([issue(1, labels: ['epic'], body: '- [ ] #2'), issue(2, pr: true)])
      expect(links).to be_empty
      expect(skipped).to eq [[2, 1, 'no such issue']]
    end

    it 'skips a child that does not exist' do
      links, skipped = described_class.plan([issue(1, labels: ['epic'], body: '- [ ] #99')])
      expect(links).to be_empty
      expect(skipped).to eq [[99, 1, 'no such issue']]
    end

    it 'skips a child that is already linked to this parent' do
      links, skipped = described_class.plan([issue(1, labels: ['epic'], body: '- [ ] #2'), issue(2, parent: 1)])
      expect(links).to be_empty
      expect(skipped).to eq [[2, 1, 'already linked']]
    end

    it 'skips a child that already has a different parent' do
      _links, skipped = described_class.plan([issue(1, labels: ['epic'], body: '- [ ] #2'), issue(2, parent: 9)])
      expect(skipped).to eq [[2, 1, 'already a sub-issue of #9']]
    end

    it 'gives a child listed under two parents to the lower numbered one' do
      links, skipped = described_class.plan([issue(1, labels: ['epic'], body: '- [ ] #3'), issue(2, labels: ['epic'], body: '- [ ] #3'), issue(3)])
      expect(links.map { |l| [l.parent, l.child] }).to eq [[1, 3]]
      expect(skipped).to eq [[3, 2, 'also listed under #1']]
    end

    it 'skips an issue listed in its own task list' do
      _links, skipped = described_class.plan([issue(1, labels: ['epic'], body: '- [ ] #1')])
      expect(skipped).to eq [[1, 1, 'is its own parent']]
    end

    it 'lists a repeated child once' do
      links, = described_class.plan([issue(1, labels: ['epic'], body: "- [ ] #2\n- [ ] #2\n"), issue(2)])
      expect(links.length).to eq 1
    end

    it 'lets a parent also be a child, as epics are under the roadmap' do
      links, = described_class.plan([issue(1, labels: ['roadmap'], body: '- [ ] #2'), issue(2, labels: ['epic'], body: '- [ ] #3'), issue(3)])
      expect(links.map { |l| [l.parent, l.child] }).to eq [[1, 2], [2, 3]]
    end
  end

  # A client that records writes and serves canned reads.
  class FakeLinkClient
    attr_reader :linked, :events
    attr_accessor :visible, :suspended

    def initialize(issues, events)
      @issues = issues
      @events = events
      @linked = []
      @visible = true
      @suspended = false
    end

    def link_issues = @issues

    def link(parent, child_id)
      @events << [:link, parent, child_id]
      @linked << [parent, child_id]
    end

    def account_active!
      raise SeedIssues::Suspected, 'suspended' if @suspended
    end

    def public_sub_issue_numbers(parent)
      @events << [:read, parent]
      @visible ? @linked.select { |p, _| p == parent }.map { |_, id| id / 1000 } : []
    end
  end

  describe '.run' do
    let(:events) { [] }
    let(:out) { StringIO.new }
    let(:sleeps) { [] }
    let(:sleeper) { ->(s) { events << [:sleep, s]; sleeps << s } }
    let(:issues) { [issue(1, labels: ['epic'], body: "- [ ] #2\n- [ ] #3\n- [ ] #4\n"), issue(2), issue(3), issue(4)] }
    let(:client) { FakeLinkClient.new(issues, events) }

    def run(**opts)
      described_class.run(repo: 'o/r', apply: true, out: out, client: client, sleeper: sleeper, rng: Random.new(1),
                          min_pause: 100.0, max_pause: 200.0, **opts)
    end

    it 'does nothing but print the plan on a dry run' do
      expect(described_class.run(repo: 'o/r', apply: false, out: out, client: client, sleeper: sleeper)).to be true
      expect(client.linked).to be_empty
      expect(sleeps).to be_empty
      expect(out.string).to include('Dry run for o/r. 3 links to make', '[+] #2 under #1')
    end

    it 'makes every link and returns true' do
      expect(run).to be true
      expect(client.linked).to eq [[1, 2000], [1, 3000], [1, 4000]]
    end

    it 'waits before the second and third write, not the first' do
      run
      pauses = sleeps.select { |s| s >= 100 }
      expect(pauses.length).to eq 2
      expect(pauses).to all(be_between(100.0, 200.0))
    end

    it 'does not wait before the first write' do
      run
      expect(events.first).to eq [:link, 1, 2000]
    end

    it 'checks each link as an anonymous reader before the next write' do
      run
      kinds = events.map(&:first)
      expect(kinds.each_cons(2).any? { |a, b| a == :link && b == :sleep }).to be true
      expect(events.index([:read, 1])).to be > events.index([:link, 1, 2000])
      expect(events.index([:link, 1, 3000])).to be > events.index([:read, 1])
    end

    it 'stops with Suspected and makes no more links when a link is not visible' do
      client.visible = false
      expect { run }.to raise_error(SeedIssues::Suspected, /not a visible sub-issue/)
      expect(client.linked.length).to eq 1
    end

    it 'looks twice before giving up' do
      client.visible = false
      expect { run }.to raise_error(SeedIssues::Suspected)
      expect(events.count { |e| e.first == :read }).to eq 2
    end

    it 'stops when the account is suspended' do
      client.suspended = true
      expect { run }.to raise_error(SeedIssues::Suspected, /suspended/)
    end

    it 'stops at the limit, says what remains and returns false' do
      expect(run(limit: 2)).to be false
      expect(client.linked.length).to eq 2
      expect(out.string).to include('Stopped at the limit of 2. 1 links remain')
    end

    it 'skips links that already exist and so is safe to run again' do
      done = [issue(1, labels: ['epic'], body: "- [ ] #2\n- [ ] #3\n"), issue(2, parent: 1), issue(3, parent: 1)]
      expect(described_class.run(repo: 'o/r', apply: true, out: out, client: FakeLinkClient.new(done, events), sleeper: sleeper)).to be true
      expect(events.select { |e| e.first == :link }).to be_empty
      expect(out.string).to include('[-] #2 under #1: already linked')
    end
  end

  describe '.wait_for_seed' do
    let(:out) { StringIO.new }
    let(:sleeps) { [] }
    let(:sleeper) { ->(s) { sleeps << s } }

    def wait(issues_by_poll, running_by_poll, expected: 2, **opts)
      issues = issues_by_poll.dup
      running = running_by_poll.dup
      client = Object.new
      client.define_singleton_method(:account_active!) { nil }
      client.define_singleton_method(:link_issues) { issues.length > 1 ? issues.shift : issues.first }
      described_class.wait_for_seed(client: client, expected: expected, out: out, sleeper: sleeper,
                                    seeding: -> { running.length > 1 ? running.shift : running.first }, **opts)
    end

    let(:epic) { issue(1, labels: ['epic'], body: '- [ ] #2') }
    let(:done) { [epic, issue(2)] }

    it 'is ready when all issues exist and seeding has stopped' do
      expect(wait([done], [false]).status).to eq :ready
      expect(sleeps).to be_empty
    end

    it 'keeps waiting while seeding runs, then is ready' do
      expect(wait([[epic], done, done], [true, true, false]).status).to eq :ready
      expect(sleeps).to eq [120, 120]
    end

    it 'does not link while seeding is still running even if the count is reached' do
      expect(wait([done, done], [true, false]).status).to eq :ready
      expect(sleeps.length).to eq 1
    end

    it 'gives up when seeding has stopped short of the expected count' do
      r = wait([[epic]], [false])
      expect(r.status).to eq :gave_up
      expect(r.message).to include('1 of 2 issues')
    end

    it 'gives up when a parent body still says link pending' do
      pending_epic = issue(1, labels: ['epic'], body: "- [ ] #2\n(link pending)")
      r = wait([[pending_epic, issue(2)]], [false])
      expect(r.status).to eq :gave_up
      expect(r.message).to include('pending links are still present')
    end

    it 'ignores link pending text in issues that are not parents' do
      other = issue(2, labels: ['task'], body: '(link pending)')
      expect(wait([[epic, other]], [false]).status).to eq :ready
    end

    it 'gives up after the timeout' do
      ticks = [0, 10, 5000].each
      r = wait([[epic]], [true], timeout: 100, clock: -> { ticks.next })
      expect(r.status).to eq :gave_up
      expect(r.message).to include('after 100 seconds')
    end

    it 'does not count pull requests' do
      pr = issue(2, pr: true)
      expect(wait([[epic, pr]], [false]).status).to eq :gave_up
    end

    it 'raises when the account is suspended' do
      client = Object.new
      client.define_singleton_method(:account_active!) { raise SeedIssues::Suspected, 'suspended' }
      expect { described_class.wait_for_seed(client: client, expected: 1, out: out, sleeper: sleeper) }.to raise_error(SeedIssues::Suspected)
    end
  end

  describe LinkSubissues::Client do
    let(:client) { described_class.new('o/r') }

    it 'links with the numeric id, sent as an integer field, through gh with no shell' do
      expect(client).to receive(:gh).with('api', '-X', 'POST', 'repos/o/r/issues/14/sub_issues', '-F', 'sub_issue_id=7392609910')
      client.link(14, 7_392_609_910)
    end

    it 'reads issues with ids, labels and the parent number' do
      row = { 'number' => 15, 'id' => 5, 'title' => 't', 'body' => 'b', 'pr' => false, 'labels' => ['task'], 'parent_number' => 14 }
      allow(client).to receive(:gh).and_return("#{JSON.generate(row)}\n")
      expect(client.link_issues).to eq [row]
      expect(client).to have_received(:gh).with('api', '--paginate', 'repos/o/r/issues?state=all&per_page=100', '--jq', include('parent_issue_url'))
    end
  end

  describe LinkSubissues::Verifier do
    it 'reports ok when the child is listed and sleeps first' do
      out = StringIO.new
      sleeps = []
      client = instance_double(LinkSubissues::Client, account_active!: nil, public_sub_issue_numbers: [5])
      v = described_class.new(out, client, rng: Random.new(1), sleeper: ->(s) { sleeps << s })
      expect(v.check(1, 5)).to be true
      expect(sleeps.length).to eq 1
      expect(out.string).to include('[ok] #5 is a visible sub-issue of #1')
    end
  end
end
