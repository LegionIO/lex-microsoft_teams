# frozen_string_literal: true

require 'spec_helper'
require 'sequel'
require 'sqlite3'
require 'legion/data'

RSpec.describe Legion::Extensions::MicrosoftTeams::Runners::ProfileIngest do
  let(:runner) { Object.new.extend(described_class) }
  let(:storage) { Legion::Extensions::MicrosoftTeams::Runners::Storage }
  let(:tenant_id) { '11111111-1111-1111-1111-111111111111' }
  let(:owner_id) { '22222222-2222-2222-2222-222222222222' }
  let(:token) do
    claims = { tid: tenant_id, oid: owner_id, scp: 'Chat.Read People.Read OnlineMeetings.Read', exp: Time.now.to_i + 600 }
    "header.#{Base64.urlsafe_encode64(Legion::JSON.dump(claims), padding: false)}.signature"
  end
  let(:memory_runner) { double('memory_runner') }
  let(:transformer) { double('transformer', transform: { result: { summary: 'Discuss the complete plan' } }) }
  let(:traces) { [] }
  let(:persistence_enabled) { true }
  let(:message) do
    { 'id' => 'message-1', 'createdDateTime' => '2026-10-30T12:00:00Z',
      'body' => { 'contentType' => 'html', 'content' => '<b>The complete plan</b><br>Final detail' },
      'from' => { 'user' => { 'id' => owner_id, 'displayName' => 'Jane' } },
      'attachments' => [{ 'id' => 'attachment-1', 'contentType' => 'reference', 'contentUrl' => 'https://example.com/plan' }] }
  end
  let(:meeting) do
    { 'id' => 'meeting-1', 'subject' => 'Planning', 'startDateTime' => '2026-10-31T12:00:00Z',
      'participants' => { 'attendees' => [] }, 'joinWebUrl' => 'https://teams.microsoft.com/meet/planning' }
  end
  let(:responses) do
    {
      '/v1.0/me'                    => { 'id' => owner_id, 'displayName' => 'Jane', 'mail' => 'jane@example.com' },
      '/v1.0/me/presence'           => { 'availability' => 'Available' },
      '/v1.0/me/people'             => { 'value' => [
        { 'id' => 'alice', 'displayName' => 'Alice', 'scoredEmailAddresses' => [{ 'address' => 'alice@example.com', 'relevanceScore' => 5.0 }] },
        { 'id' => 'bob', 'displayName' => 'Bob', 'scoredEmailAddresses' => [{ 'address' => 'bob@example.com', 'relevanceScore' => 8.0 }] }
      ] },
      '/v1.0/me/chats'              => { 'value' => [{ 'id' => 'chat-1', 'chatType' => 'oneOnOne' }] },
      '/v1.0/chats/chat-1/members'  => { 'value' => [{ 'id' => 'member-1', 'userId' => owner_id, 'displayName' => 'Jane', 'email' => 'jane@example.com' }] },
      '/v1.0/chats/chat-1/messages' => { 'value' => [message] },
      '/v1.0/me/joinedTeams'        => { 'value' => [{ 'id' => 'team-1', 'displayName' => 'Platform' }] },
      '/v1.0/teams/team-1/members'  => { 'value' => [{ 'id' => 'member-1', 'userId' => owner_id, 'displayName' => 'Jane' }] },
      '/v1.0/me/onlineMeetings'     => { 'value' => [meeting] }
    }
  end

  before do
    @db = Sequel.sqlite
    Sequel.extension :migration
    source_root = File.expand_path('../../../../../lib/legion/extensions/microsoft_teams/data', __dir__)
    Sequel::Migrator.run(@db, File.join(source_root, 'migrations'))
    allow(Legion::Data).to receive(:connected?).and_return(true)
    allow(Legion::Data::Connection).to receive(:sequel).and_return(@db)
    allow(Legion::Cache).to receive(:connected?).and_return(false)
    stub_const('Legion::Extensions::MicrosoftTeams::Data::Model', Module.new)
    Dir.glob(File.join(source_root, 'models/*.rb')).each { |path| load path }
    allow(Legion::Extensions::MicrosoftTeams::Runners::IdentityDiscovery).to receive(:observe_person)
      .and_return(identity_id: 7, principal_id: 17)
    stub_const('Legion::Identity::Process', double('process_identity', db_principal_id: 17))
    stub_const('Legion::Extensions::Agentic::Memory::Trace::Runners::Traces', Module.new)
    stub_const('Legion::Extensions::Transformer::Client', Class.new)
    allow(Legion::Extensions::Transformer::Client).to receive(:new).and_return(transformer)
    allow(memory_runner).to receive(:store_trace) { |**trace|
      traces << trace
      { trace_id: "trace-#{traces.length}" }
    }
    allow(runner).to receive(:memory_runner).and_return(memory_runner)
    allow(runner).to receive(:permission_denied?).and_return(false)
    allow(runner).to receive(:record_denial)

    connection = Faraday.new(url: 'https://graph.microsoft.com/v1.0') do |conn|
      conn.use Legion::Extensions::MicrosoftTeams::Faraday::ReadStore,
               configuration: { enabled: persistence_enabled, authorization_ttl: 300 }, refresh: true
      conn.response :json
      conn.headers['Authorization'] = "Bearer #{token}"
      conn.adapter :test do |stub|
        stub.get(%r{\A/v1\.0/}) do |env|
          [200, { 'Content-Type' => 'application/json' }, Legion::JSON.dump(responses.fetch(env.url.path))]
        end
      end
    end
    allow(runner).to receive(:graph_connection).and_return(connection)
  end

  after { @db.disconnect }

  def reader_key
    storage.reader_context(token_hash: Digest::SHA256.hexdigest(token)).fetch(:reader_key)
  end

  def persisted_message
    storage.source_message(reader_key: reader_key, source_path: '/chats/chat-1/messages/message-1')
  end

  describe '#ingest_self' do
    it 'persists the complete profile before returning it without creating an identity trace' do
      result = runner.ingest_self(token: token)
      resource = storage.read_resources(reader_key: reader_key, kind: 'profile')[:resources].first
      expect(resource).to include(body: responses['/v1.0/me'])
      expect(result[:profile]).to eq(resource[:body])
      expect(traces).to eq([])
    end
  end

  describe '#ingest_people' do
    it 'ranks people without losing the persisted source records or creating identity traces' do
      result = runner.ingest_people(token: token)
      expect(result[:people].map { |person| person['displayName'] }).to eq(%w[Bob Alice])
      sources = storage.read_resources(reader_key: reader_key, kind: 'person')[:resources]
      expect(sources.map { |resource| resource[:body] }).to match_array(responses['/v1.0/me/people']['value'])
      expect(traces).to eq([])
    end

    it 'does not fetch a resource whose permission was previously denied' do
      allow(runner).to receive(:permission_denied?).with('/me/people').and_return(true)
      responses.delete('/v1.0/me/people')
      expect(runner.ingest_people(token: token)).to include(skipped: true, reason: :permission_denied)
      expect(traces).to eq([])
    end
  end

  describe '#ingest_conversations' do
    it 'discovers and durably stores raw messages even with no people or optional memory extension' do
      hide_const('Legion::Extensions::Agentic::Memory::Trace::Runners::Traces')
      expect(runner.ingest_conversations(token: token, people: [])).to include(ingested: 0, source_conversations: 1)
      expect(persisted_message).to include(success: true, message: include(raw: message))
      expect(traces).to eq([])
    end

    it 'creates reader-bound derived content with lineage only after the raw source is durable' do
      allow(memory_runner).to receive(:store_trace) do |**trace|
        expect(persisted_message).to include(success: true, message: include(raw: message))
        traces << trace
        { trace_id: 'trace-1' }
      end
      runner.ingest_conversations(token: token, people: [])
      expect(traces.length).to eq(1)
      expect(Legion::JSON.load(traces.first[:content_payload])).to include(
        reader_key: reader_key, source_paths: ['/chats/chat-1/messages/message-1'],
        summary: { summary: 'Discuss the complete plan' }
      )
    end

    it 'retains source content without projecting into a different process principal' do
      allow(Legion::Identity::Process).to receive(:db_principal_id).and_return(99)
      runner.ingest_conversations(token: token, people: [])
      expect(persisted_message).to include(success: true, message: include(raw: message))
      expect(traces).to eq([])
      expect(transformer).not_to have_received(:transform)
    end

    it 'does not derive when the source observation has been revoked' do
      allow(storage).to receive(:source_message).and_wrap_original do |original, **arguments|
        storage.invalidate_reader(reader_key: arguments[:reader_key], resource_path: arguments[:source_path])
        original.call(**arguments)
      end
      runner.ingest_conversations(token: token, people: [])
      expect(traces).to eq([])
      expect(transformer).not_to have_received(:transform)
    end

    it 'retains raw data after memory fails and never replays an uncertain projection' do
      attempts = 0
      allow(memory_runner).to receive(:store_trace) do
        attempts += 1
        raise IOError, 'Memory unavailable'
      end
      2.times { runner.ingest_conversations(token: token, people: []) }
      expect(attempts).to eq(1)
      expect(persisted_message).to include(success: true, message: include(raw: message))
      expect(@db[:teams_projection_claims].select_map(:status)).to eq(['unknown'])
    end

    it 'continues collecting and projecting unrelated conversations after Memory rejects a summary' do
      responses['/v1.0/me/chats']['value'] << { 'id' => 'chat-2', 'chatType' => 'oneOnOne' }
      responses['/v1.0/chats/chat-2/members'] = { 'value' => [] }
      responses['/v1.0/chats/chat-2/messages'] = { 'value' => [message.merge('id' => 'message-2')] }
      outcomes = [{ success: false, trace_id: 'rejected' }, { trace_id: 'accepted' }]
      attempts = 0
      allow(memory_runner).to receive(:store_trace) {
        attempts += 1
        outcomes.shift
      }

      expect(runner.ingest_conversations(token: token, people: [])).to include(ingested: 1, source_conversations: 2)
      expect(@db[:teams_projection_claims].order(:source_key).select_map(:status)).to eq(%w[failed completed])
      expect(storage.source_message(reader_key: reader_key, source_path: '/chats/chat-2/messages/message-2'))
        .to include(success: true, message: include(raw: message.merge('id' => 'message-2')))
      expect(runner.ingest_conversations(token: token, people: [])).to include(ingested: 0, source_conversations: 2)
      expect(attempts).to eq(2)
    end

    context 'when the durable store is disabled' do
      let(:persistence_enabled) { false }

      it 'does not treat a successful Graph response as persisted source evidence' do
        expect(runner.ingest_conversations(token: token, people: [])).to include(ingested: 0)
        expect(traces).to eq([])
        expect(transformer).not_to have_received(:transform)
      end
    end
  end

  describe '#ingest_teams_and_meetings' do
    it 'persists meeting metadata without optional memory and preserves the full source' do
      hide_const('Legion::Extensions::Agentic::Memory::Trace::Runners::Traces')
      expect(runner.ingest_teams_and_meetings(token: token)).to include(teams: 0, meetings: 0, source_teams: 1, source_meetings: 1)
      resources = storage.read_resources(reader_key: reader_key, kind: 'meeting')[:resources]
      expect(resources).to include(include(resource_path: '/me/onlineMeetings/meeting-1', body: meeting))
      expect(traces).to eq([])
    end

    it 'preserves reader and source lineage in both team and meeting projections' do
      runner.ingest_teams_and_meetings(token: token)
      payloads = traces.map { |trace| Legion::JSON.load(trace[:content_payload]) }
      expect(payloads).to contain_exactly(
        include(team: 'Platform', members: ['Jane'], reader_key: reader_key, source_paths: ['/teams/team-1/members']),
        include(subject: 'Planning', joinWebUrl: meeting['joinWebUrl'], reader_key: reader_key, source_paths: ['/me/onlineMeetings/meeting-1'])
      )
    end

    it 'finalizes rejected and unacknowledged organization writes without replay or source loss' do
      outcomes = [{ success: false }, {}]
      attempts = 0
      allow(memory_runner).to receive(:store_trace) {
        attempts += 1
        outcomes.shift
      }

      expect(runner.ingest_teams_and_meetings(token: token)).to include(teams: 0, meetings: 0, source_teams: 1, source_meetings: 1)
      expect(@db[:teams_projection_claims].where(projection: 'team_trace').select_map(:status)).to eq(['failed'])
      expect(@db[:teams_projection_claims].where(projection: 'meeting_trace').select_map(:status)).to eq(['unknown'])
      expect(storage.read_resources(reader_key: reader_key, kind: 'meeting')[:resources]).to include(include(body: meeting))
      runner.ingest_teams_and_meetings(token: token)
      expect(attempts).to eq(2)
    end

    it 'continues collecting meetings after an uncertain team write' do
      allow(memory_runner).to receive(:store_trace) do |**trace|
        raise IOError, 'write outcome lost' if trace[:type] == :semantic

        { trace_id: 'meeting-trace' }
      end
      expect(runner.ingest_teams_and_meetings(token: token)).to include(teams: 0, meetings: 1, source_teams: 1, source_meetings: 1)
      expect(@db[:teams_projection_claims].where(projection: 'team_trace').select_map(:status)).to eq(['unknown'])
      expect(@db[:teams_projection_claims].where(projection: 'meeting_trace').select_map(:status)).to eq(['completed'])
      expect(storage.read_resources(reader_key: reader_key, kind: 'meeting')[:resources]).to include(include(body: meeting))
    end

    it 'does not project organizational sources into another principal' do
      allow(Legion::Identity::Process).to receive(:db_principal_id).and_return(99)
      runner.ingest_teams_and_meetings(token: token)
      expect(storage.read_resources(reader_key: reader_key, kind: 'meeting')[:resources]).to include(include(body: meeting))
      expect(traces).to eq([])
    end
  end
end
