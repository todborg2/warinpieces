# frozen_string_literal: true

require 'tmpdir'
require 'stringio'
require_relative '../buzzsprout'
require_relative '../buzzsprout_spike'

TOKEN = 'tok_SECRET_9f3a'

# Records requests and answers from a queue of canned responses.
class FakeTransport
  attr_reader :requests

  def initialize(*responses)
    @responses = responses
    @requests = []
  end

  def request(method, url, headers: {}, body: nil, body_file: nil)
    @requests << { method: method, url: url, headers: headers, body: body, body_file: body_file }
    @responses.shift || raise("no canned response left for #{method} #{url}")
  end
end

def ok(body, code: 200, headers: {})
  Buzzsprout::Response.new(code, headers, body.is_a?(String) ? body : JSON.generate(body))
end

RSpec.describe Buzzsprout::Bundle do
  def bundle_file(text)
    dir = Dir.mktmpdir
    path = File.join(dir, 'b')
    File.write(path, text)
    path
  end

  it 'reads KEY=value lines and ignores everything else' do
    b = described_class.load(bundle_file("note\nPODCAST_ID=1\napi_token=no\nAPI_TOKEN=#{TOKEN}\n"))
    expect(b.fetch('PODCAST_ID')).to eq '1'
    expect(b.fetch('API_TOKEN')).to eq TOKEN
    expect(b.keys).to eq %w[PODCAST_ID API_TOKEN]
  end

  it 'keeps an equals sign inside a value' do
    expect(described_class.load(bundle_file("RSS_FEED=https://x.test/a?b=c\n")).fetch('RSS_FEED')).to eq 'https://x.test/a?b=c'
  end

  it 'names the missing key without any value' do
    b = described_class.load(bundle_file("API_TOKEN=#{TOKEN}\n"))
    expect { b.fetch('PODCAST_ID') }.to raise_error(Buzzsprout::Error, /PODCAST_ID/)
  end

  it 'fails clearly when the file is missing' do
    expect { described_class.load('/nonexistent/bundle') }.to raise_error(Buzzsprout::Error, /no secret bundle/)
  end

  it 'never shows values in inspect or to_s' do
    b = described_class.new('API_TOKEN' => TOKEN)
    expect(b.inspect).not_to include(TOKEN)
    expect(b.to_s).not_to include(TOKEN)
    expect(b.inspect).to include('API_TOKEN')
  end
end

RSpec.describe Buzzsprout::Client do
  def client(*responses)
    transport = FakeTransport.new(*responses)
    tick = 0.0
    [described_class.new(token: TOKEN, podcast_id: '42', transport: transport, sleeper: ->(_) {},
                         monotonic: -> { tick += 100 }), transport]
  end

  it 'sends the token, user agent and accept headers' do
    c, t = client(ok([]))
    c.podcasts
    h = t.requests.first[:headers]
    expect(h['Authorization']).to eq "Token token=#{TOKEN}"
    expect(h['User-Agent']).to eq Buzzsprout::USER_AGENT
    expect(h['Accept']).to eq 'application/json'
    expect(t.requests.first[:url]).to eq 'https://www.buzzsprout.com/api/podcasts'
  end

  it 'creates an episode with a JSON body' do
    c, t = client(ok({ 'id' => 7 }, code: 201))
    c.create_episode(title: 'T', private: true)
    req = t.requests.first
    expect(req[:method]).to eq :post
    expect(req[:url]).to end_with('/api/42/episodes')
    expect(JSON.parse(req[:body])).to eq('title' => 'T', 'private' => true)
    expect(req[:headers]['Content-Type']).to include('application/json')
  end

  it 'patches an episode' do
    c, t = client(ok({ 'id' => 7 }))
    c.update_episode(7, private: false, published_at: '2027-01-01T00:00:00Z')
    expect(t.requests.first[:method]).to eq :patch
    expect(t.requests.first[:url]).to end_with('/api/42/episodes/7')
  end

  it 'starts an upload and returns the upload hash' do
    c, t = client(ok({ 'upload' => { 'id' => 'u', 'upload_url' => 'https://up.test/x' } }, code: 201))
    up = c.start_upload(7, filename: 'a.mp3', type: 'audio/mpeg', byte_size: 10)
    expect(up['id']).to eq 'u'
    expect(JSON.parse(t.requests.first[:body])).to eq('filename' => 'a.mp3', 'type' => 'audio/mpeg', 'byte_size' => 10)
  end

  it 'puts the file without the Authorization header' do
    c, t = client(ok('', code: 200))
    c.put_file('https://up.test/x', '/tmp/a.mp3')
    h = t.requests.first[:headers]
    expect(h).not_to have_key('Authorization')
    expect(t.requests.first[:body_file]).to eq '/tmp/a.mp3'
  end

  it 'fails when the file PUT fails' do
    c, = client(ok('', code: 403))
    expect { c.put_file('https://up.test/x', '/tmp/a.mp3') }.to raise_error(Buzzsprout::Error, /403/)
  end

  it 'URL-encodes the upload id when completing' do
    c, t = client(ok({ 'id' => 7 }))
    c.complete_upload(7, 'a/b c')
    expect(t.requests.first[:url]).to end_with('/uploads/a%2Fb+c/complete')
  end

  it 'asks for a page when given one' do
    c, t = client(ok([]))
    c.episodes(page: 2)
    expect(t.requests.first[:url]).to end_with('/api/42/episodes?page=2')
  end

  it 'retries a 429 and then succeeds' do
    sleeps = []
    t = FakeTransport.new(ok({ 'error' => 'slow' }, code: 429), ok([]))
    tick = 0.0
    c = described_class.new(token: TOKEN, podcast_id: '42', transport: t, sleeper: ->(s) { sleeps << s },
                            monotonic: -> { tick += 100 })
    expect(c.podcasts).to eq []
    expect(t.requests.length).to eq 2
    expect(sleeps).to eq [10]
  end

  it 'gives up after the retry limit' do
    c, t = client(*Array.new(4) { ok('x', code: 503) })
    expect { c.podcasts }.to raise_error(Buzzsprout::Error, /503/)
    expect(t.requests.length).to eq 4
  end

  it 'does not retry a 401 or a 422' do
    c, t = client(ok('"Bad credentials"', code: 401))
    expect { c.podcasts }.to raise_error(Buzzsprout::Error, /401/)
    expect(t.requests.length).to eq 1
  end

  it 'redacts the token from error messages' do
    c, = client(ok("echoed #{TOKEN} here", code: 400))
    expect { c.podcasts }.to raise_error(Buzzsprout::Error) { |e| expect(e.message).not_to include(TOKEN) }
  end

  it 'reports non-JSON bodies without including them' do
    c, = client(ok('<html>nope</html>'))
    expect { c.podcasts }.to raise_error(Buzzsprout::Error, /non-JSON/)
  end
end

RSpec.describe Buzzsprout::Client, 'rate limiting' do
  # A fake clock that only moves when the client sleeps or the test advances it.
  let(:now) { [100.0] }
  let(:sleeps) { [] }
  let(:sleeper) { ->(s) { sleeps << s; now[0] += s } }

  def client(transport, interval: 2.0)
    described_class.new(token: TOKEN, podcast_id: '42', transport: transport, sleeper: sleeper,
                        min_interval: interval, monotonic: -> { now[0] })
  end

  it 'does not wait before the first request' do
    client(FakeTransport.new(ok([]))).podcasts
    expect(sleeps).to be_empty
  end

  it 'spaces back to back requests by the minimum interval' do
    c = client(FakeTransport.new(ok([]), ok([]), ok([])))
    3.times { c.podcasts }
    expect(sleeps).to eq [2.0, 2.0]
  end

  it 'waits only for the time that has not already passed' do
    c = client(FakeTransport.new(ok([]), ok([])))
    c.podcasts
    now[0] += 1.5
    c.podcasts
    expect(sleeps).to eq [0.5]
  end

  it 'does not wait when enough time has passed' do
    c = client(FakeTransport.new(ok([]), ok([])))
    c.podcasts
    now[0] += 5
    c.podcasts
    expect(sleeps).to be_empty
  end

it 'adds no extra wait after a 429 backoff that is already longer than the interval' do
  c = client(FakeTransport.new(ok('x', code: 429), ok([])))
  c.podcasts
  expect(sleeps).to eq [10]
end

  it 'does not throttle the file PUT to the upload host' do
    c = client(FakeTransport.new(ok([]), ok('', code: 200)))
    c.podcasts
    c.put_file('https://up.test/x', '/tmp/a.mp3')
    expect(sleeps).to be_empty
  end

  it 'keeps the default under half of the documented 60 per minute' do
    expect(Buzzsprout::Client::MIN_INTERVAL).to be >= 2.0
  end
end

RSpec.describe 'Buzzsprout.status_of' do
  let(:now) { Time.utc(2026, 12, 30, 12) }

  it 'is draft when private' do
    expect(Buzzsprout.status_of({ 'private' => true, 'published_at' => '2027-01-01T00:00:00Z' }, now: now)).to eq 'draft'
  end

  it 'is scheduled when public with a future date' do
    expect(Buzzsprout.status_of({ 'private' => false, 'published_at' => '2027-01-01T00:00:00-05:00' }, now: now)).to eq 'scheduled'
  end

  it 'is published when public with a past date' do
    expect(Buzzsprout.status_of({ 'private' => false, 'published_at' => '2026-12-01T00:00:00-05:00' }, now: now)).to eq 'published'
  end

  it 'compares instants across timezone offsets' do
    ep = { 'private' => false, 'published_at' => '2026-12-30T08:00:00-05:00' }
    expect(Buzzsprout.status_of(ep, now: Time.utc(2026, 12, 30, 12, 59))).to eq 'scheduled'
    expect(Buzzsprout.status_of(ep, now: Time.utc(2026, 12, 30, 13, 1))).to eq 'published'
  end
end

RSpec.describe BuzzsproutSpike do
  let(:now) { Time.utc(2026, 12, 30, 12) }
  let(:io) { StringIO.new }
  let(:audio) { File.join(Dir.mktmpdir, 'a.mp3').tap { |p| File.write(p, 'x' * 10) } }

  def spike(*api_responses, feed: nil, transport: FakeTransport.new)
    t = FakeTransport.new(*api_responses)
    client = Buzzsprout::Client.new(token: TOKEN, podcast_id: '42', transport: t, sleeper: ->(_) {})
    [described_class.new(client: client, io: io, feed: feed, transport: transport, clock: -> { now }, sleeper: ->(_) {}), t]
  end

  it 'read checks list podcasts and classify episodes' do
    eps = [{ 'id' => 1, 'title' => 'A', 'private' => false, 'published_at' => '2027-01-01T00:00:00Z' }]
    s, = spike(ok([{ 'id' => 42, 'title' => 'Test' }]), ok(eps), ok([]))
    s.read_checks
    expect(io.string).to include('42  Test', '1  scheduled  A', 'page 2 returned 0')
  end

  it 'notes when page 2 repeats page 1' do
    eps = [{ 'id' => 1, 'title' => 'A', 'private' => true, 'published_at' => '2027-01-01T00:00:00Z' }]
    s, = spike(ok([]), ok(eps), ok(eps))
    s.read_checks
    expect(io.string).to include('ignores ?page')
  end

  describe '#write_checks' do
    let(:sched) { { 'id' => 9, 'title' => 'T', 'private' => false, 'published_at' => '2027-01-29T12:00:00.000+00:00', 'duration' => 3 } }
    let(:responses) do
      [ok({ 'id' => 9, 'title' => 'API spike 2026-12-30 12:00 (delete me)', 'private' => true, 'published_at' => '2026-12-30T12:00:00Z' }, code: 201),
       ok({ 'upload' => { 'id' => 'u1', 'multipart' => false, 'upload_url' => 'https://up.test/x' } }, code: 201),
       ok('', code: 200),
       ok({ 'id' => 9 }),
       ok({ 'id' => 9, 'duration' => -1 }),
       ok({ 'id' => 9, 'duration' => 3 }),
       ok(sched),
       ok([sched]),
       ok(sched.merge('private' => true))]
    end

    it 'creates, uploads, waits, schedules, lists and unschedules, in that order' do
      s, t = spike(*responses)
      expect(s.write_checks(audio)).to eq 9
      calls = t.requests.map { |r| [r[:method], r[:url].sub('https://www.buzzsprout.com', '')] }
      expect(calls).to eq [
        [:post, '/api/42/episodes'],
        [:post, '/api/42/episodes/9/uploads'],
        [:put, 'https://up.test/x'],
        [:post, '/api/42/episodes/9/uploads/u1/complete'],
        [:get, '/api/42/episodes/9'],
        [:get, '/api/42/episodes/9'],
        [:patch, '/api/42/episodes/9'],
        [:get, '/api/42/episodes'],
        [:patch, '/api/42/episodes/9']
      ]
    end

    it 'creates the episode private and schedules 30 days out with an offset' do
      s, t = spike(*responses)
      s.write_checks(audio)
      expect(JSON.parse(t.requests[0][:body])['private']).to be true
      patch = JSON.parse(t.requests[6][:body])
      expect(patch['private']).to be false
      expect(patch['published_at']).to eq '2027-01-29T12:00:00Z'
      expect(JSON.parse(t.requests[8][:body])).to eq('private' => true)
    end

    it 'reports the scheduled status and prints no secret' do
      s, = spike(*responses)
      s.write_checks(audio)
      expect(io.string).to include('status scheduled')
      expect(io.string).not_to include(TOKEN)
    end

    it 'declares the PUT size from the file' do
      s, t = spike(*responses)
      s.write_checks(audio)
      expect(JSON.parse(t.requests[1][:body])['byte_size']).to eq 10
    end

    it 'rejects an unsupported audio type before uploading' do
      s, = spike(*responses)
      expect { s.write_checks('/tmp/x.wav') }.to raise_error(Buzzsprout::Error, /unsupported/)
    end

    it 'checks the RSS feed and reports whether the title appears' do
      feed = FakeTransport.new(ok('<rss><item><title>other</title></item></rss>'))
      s, = spike(*responses, feed: 'https://feed.test/x.rss', transport: feed)
      s.write_checks(audio)
      expect(io.string).to include('1 items, scheduled episode in feed: false')
      expect(feed.requests.first[:headers]).not_to have_key('Authorization')
    end

it 'treats a duration of 0 as processed' do
  zero = responses.dup
  zero[5] = ok({ 'id' => 9, 'duration' => 0 })
  s, = spike(*zero)
  s.write_checks(audio)
  expect(io.string).to include('duration 0 after processing')
end

    it 'gives up if the episode never gets a duration' do
      slow = responses[0, 4] + Array.new(24) { ok({ 'id' => 9, 'duration' => nil }) }
      s, = spike(*slow)
      expect { s.write_checks(audio) }.to raise_error(Buzzsprout::Error, /no duration/)
    end
  end
end

RSpec.describe BuzzsproutSpike, '#go_live_check' do
  let(:start) { Time.utc(2026, 12, 30, 12, 0, 30) }
  let(:io) { StringIO.new }

  # The clock moves forward 30 seconds on every read.
  def spike(api_responses, feed_bodies: nil, timeout: 900)
    ticks = 0
    clock = -> { start + (30 * (ticks += 1) - 30) }
    t = FakeTransport.new(*api_responses)
    feed = feed_bodies && FakeTransport.new(*feed_bodies.map { |b| ok(b) })
    client = Buzzsprout::Client.new(token: TOKEN, podcast_id: '42', transport: t, sleeper: ->(_) {})
    s = described_class.new(client: client, io: io, feed: (feed && 'https://feed.test/x'), transport: feed || FakeTransport.new,
                            clock: clock, sleeper: ->(_) {})
    [s, t, timeout]
  end

  let(:title) { 'Spike' }

  def ep(published_at, private: false)
    ok({ 'id' => 9, 'title' => title, 'private' => private, 'published_at' => published_at })
  end

it 'schedules on a minute boundary 3 minutes ahead, then reports when it publishes' do
  # The clock starts at 12:00:30, so the target is 12:03:00 and the sixth poll (12:03:30) is past it.
  at = '2026-12-30T07:03:00-05:00'
  responses = [ep('2026-12-30T07:00:00-05:00', private: true), ep(at)] + Array.new(6) { ep(at) }
  feeds = Array.new(5) { '<item/>' } + ['<item>Spike</item>']
  s, t, = spike(responses, feed_bodies: feeds)
  s.go_live_check(9)
  expect(JSON.parse(t.requests[1][:body])).to eq('private' => false, 'published_at' => '2026-12-30T12:03:00Z')
  expect(io.string).to include('T-120s  status scheduled, in RSS feed: false')
  expect(io.string).to include('T+30s  status published, in RSS feed: true')
end

  it 'only prints when the state changes' do
    responses = [ep('x', private: true), ep('2026-12-30T07:03:00-05:00')] + Array.new(2) { ep('2026-12-30T07:03:00-05:00') } + [ep('2026-12-30T07:00:00-05:00')]
    s, = spike(responses)
    s.go_live_check(9)
    expect(io.string.scan('status scheduled').length).to eq 1
    expect(io.string.scan('status published').length).to eq 1
  end

  it 'finishes on published when there is no feed to check' do
    s, = spike([ep('x', private: true), ep('2026-12-30T07:00:00-05:00'), ep('2026-12-30T07:00:00-05:00')])
    expect(s.go_live_check(9)).to eq ['published', nil]
  end

  it 'raises when the episode is still not live after the timeout' do
    never = Array.new(40) { ep('2027-01-01T00:00:00Z') }
    s, = spike([ep('x', private: true)] + never)
    expect { s.go_live_check(9, timeout: 60) }.to raise_error(Buzzsprout::Error, /not live 60 seconds/)
  end
end

RSpec.describe BuzzsproutSpike, '#publish_new' do
  let(:io) { StringIO.new }
  let(:audio) { File.join(Dir.mktmpdir, 'a.mp3').tap { |p| File.write(p, 'x' * 10) } }

  it 'creates with the given title and description, uploads, then schedules and watches' do
    ticks = 0
    clock = -> { Time.utc(2026, 12, 30, 12, 0, 0) + (60 * (ticks += 1)) }
    live = ok({ 'id' => 9, 'title' => 'Plain title', 'private' => false, 'published_at' => '2026-12-30T07:01:00-05:00' })
    t = FakeTransport.new(
      ok({ 'id' => 9 }, code: 201),
      ok({ 'upload' => { 'id' => 'u1', 'multipart' => false, 'upload_url' => 'https://up.test/x' } }, code: 201),
      ok('', code: 200), ok({ 'id' => 9 }),
      ok({ 'id' => 9, 'duration' => 31 }),
      live, live, live
    )
    client = Buzzsprout::Client.new(token: TOKEN, podcast_id: '42', transport: t, sleeper: ->(_) {})
    s = described_class.new(client: client, io: io, clock: clock, sleeper: ->(_) {})
    expect(s.publish_new(title: 'Plain title', description: 'Plain description', audio_path: audio)).to eq 9
    expect(JSON.parse(t.requests[0][:body])).to eq('title' => 'Plain title', 'description' => 'Plain description', 'private' => true)
    expect(io.string).to include('duration 31 seconds after processing')
    expect(t.requests.map { |r| r[:method] }).to include(:patch)
  end
end
