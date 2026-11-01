# frozen_string_literal: true

require 'spec_helper'
require 'sequel'
require 'sqlite3'
require 'legion/data'

RSpec.describe Legion::Extensions::MicrosoftTeams::Runners::ApiIngest do
  let(:runner) { Object.new.extend(described_class) }
  let(:storage) { Legion::Extensions::MicrosoftTeams::Runners::Storage }
  let(:tenant_id) { '11111111-1111-1111-1111-111111111111' }
  let(:owner_id) { '22222222-2222-2222-2222-222222222222' }
  let(:token) do
    claims = { tid: tenant_id, oid: owner_id, scp: 'Chat.Read People.Read', exp: Time.now.to_i + 600 }
    "header.#{Base64.urlsafe_encode64(Legion::JSON.dump(claims), padding: false)}.signature"
  end
  let(:memory_runner) { double('memory_runner') }
  let(:knowledge_runner) { double('knowledge_runner') }
  let(:traces) { [] }
  let(:knowledge) { [] }
  let(:persistence_enabled) { true }
  let(:message) do
    { 'id' => 'message-1', 'createdDateTime' => '2026-10-30T12:00:00Z',
      'body' => { 'contentType' => 'html', 'content' => '<b>The complete plan</b><br>Final detail' },
      'from' => { 'user' => { 'id' => owner_id, 'displayName' => 'Jane' } },
      'attachments' => [{ 'id' => 'attachment-1', 'contentType' => 'reference', 'contentUrl' => 'https://example.com/plan' }] }
  end
  let(:responses) do
    {
      '/v1.0/me/people'             => { 'value' => [{ 'id' => 'person-1', 'displayName' => 'Jane',
                                        'scoredEmailAddresses' => [{ 'address' => 'jane@example.com' }] }] },
      '/v1.0/me/chats'              => { 'value' => [{ 'id' => 'chat-1', 'chatType' => 'oneOnOne' }] },
      '/v1.0/chats/chat-1/members'  => { 'value' => [{ 'id' => 'member-1', 'userId' => owner_id,
                                                   'displayName' => 'Jane', 'email' => 'jane@example.com' }] },
      '/v1.0/chats/chat-1/messages' => { 'value' => [message] }
    }
  end
  let(:statuses) { {} }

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
    stub_const('Legion::Extensions::Apollo::Runners::Knowledge', Module.new)
    stub_const('Legion::Data::Model::ApolloEntry', Class.new)
    allow(memory_runner).to receive(:store_trace) { |**trace|
      traces << trace
      { success: true, trace_id: traces.length }
    }
    allow(knowledge_runner).to receive(:handle_ingest) { |**entry|
      knowledge << entry
      { success: true }
    }
    allow(runner).to receive(:memory_runner).and_return(memory_runner)
    allow(runner).to receive(:apollo_knowledge_runner).and_return(knowledge_runner)
    allow(runner).to receive(:flush_trace_store)
    allow(runner).to receive(:permission_denied?).and_return(false)
    allow(runner).to receive(:record_denial)
    connection = Faraday.new(url: 'https://graph.microsoft.com/v1.0') do |conn|
      conn.use Legion::Extensions::MicrosoftTeams::Faraday::ReadStore,
               configuration: { enabled: persistence_enabled, authorization_ttl: 300 }, refresh: true
      conn.response :json
      conn.headers['Authorization'] = "Bearer #{token}"
      conn.adapter :test do |stub|
        stub.get(%r{\A/v1\.0/}) do |env|
          [statuses.fetch(env.url.path, 200), { 'Content-Type' => 'application/json' }, Legion::JSON.dump(responses.fetch(env.url.path))]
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

  it 'persists original source before emitting reader-bound versioned Memory and Apollo projections' do
    allow(memory_runner).to receive(:store_trace) do |**trace|
      expect(persisted_message).to include(success: true, message: include(raw: message))
      traces << trace
      { success: true, trace_id: 'trace-1' }
    end
    runner.ingest_api(token: token)
    source = persisted_message
    lineage = ["reader:#{reader_key}", "source_path:#{source[:source_path]}", "source_version:#{source[:source_path]}=#{source[:version]}"]
    expect(traces).to contain_exactly(include(content_payload: 'The complete plan Final detail', domain_tags: include(*lineage)))
    expect(knowledge).to contain_exactly(include(tags: include(*lineage), context: include(source_versions: { source[:source_path] => source[:version] })))
  end

  it 'keeps raw bot messages and attachments when bot projections are skipped' do
    message['from'] = { 'application' => { 'id' => 'bot-1' } }
    runner.ingest_api(token: token, skip_bots: true)
    expect(persisted_message).to include(success: true, message: include(raw: message))
    expect(traces).to eq([])
    expect(knowledge).to eq([])
  end

  it 'keeps raw messages when Memory is absent' do
    hide_const('Legion::Extensions::Agentic::Memory::Trace::Runners::Traces')
    runner.ingest_api(token: token)
    expect(persisted_message).to include(success: true, message: include(raw: message))
    expect(traces).to eq([])
    expect(knowledge).to eq([])
  end

  it 'cannot project another account into the active process principal' do
    allow(Legion::Identity::Process).to receive(:db_principal_id).and_return(99)
    runner.ingest_api(token: token)
    expect(persisted_message).to include(success: true, message: include(raw: message))
    expect(traces).to eq([])
    expect(knowledge).to eq([])
  end

  it 'does not replay an uncertain Memory write and retains all fetched sources' do
    responses['/v1.0/me/chats']['value'] << { 'id' => 'chat-2', 'chatType' => 'group' }
    responses['/v1.0/chats/chat-2/members'] = { 'value' => [] }
    responses['/v1.0/chats/chat-2/messages'] = { 'value' => [message.merge('id' => 'message-2')] }
    attempts = 0
    allow(memory_runner).to receive(:store_trace) do
      attempts += 1
      raise IOError, 'Memory unavailable'
    end
    2.times { runner.ingest_api(token: token) }
    expect(attempts).to eq(2)
    expect(persisted_message).to include(success: true, message: include(raw: message))
    expect(storage.source_message(reader_key: reader_key, source_path: '/chats/chat-2/messages/message-2'))
      .to include(success: true, message: include(raw: message.merge('id' => 'message-2')))
    expect(knowledge).to eq([])
    expect(@db[:teams_projection_claims].where(projection: 'message_trace').select_map(:status)).to eq(%w[unknown unknown])
  end

  it 'counts only Memory acknowledgments and preserves rejected and uncertain claims without replay' do
    responses['/v1.0/chats/chat-1/messages']['value'] = (1..3).map { |index| message.merge('id' => "message-#{index}") }
    outcomes = [{ success: false, trace_id: 'rejected' }, {}, { trace_id: 'accepted' }]
    attempts = 0
    allow(memory_runner).to receive(:store_trace) {
      attempts += 1
      outcomes.shift
    }

    expect(runner.ingest_api(token: token)).to include(result: include(stored: 1, source_messages: 3, skipped: 2))
    expect(@db[:teams_projection_claims].where(projection: 'message_trace').order(:source_key).select_map(:status))
      .to eq(%w[failed unknown completed])
    expect(@db[:teams_source_messages].count).to eq(3)
    expect(runner.ingest_api(token: token)).to include(result: include(stored: 0))
    expect(attempts).to eq(3)

    message['body']['content'] = 'A newer complete plan with a different source version'
    message['lastModifiedDateTime'] = '2026-10-31T13:00:00Z'
    responses['/v1.0/chats/chat-1/messages']['value'] = [message]
    outcomes << { trace_id: 'accepted-revision' }
    expect(runner.ingest_api(token: token)).to include(result: include(stored: 1))
    expect(@db[:teams_projection_claims].where(projection: 'message_trace').select_map(:status))
      .to contain_exactly('failed', 'unknown', 'completed', 'completed')
  end

  it 'counts only acknowledged Apollo entities and records every downstream outcome' do
    stub_const('Legion::Extensions::Apollo::Runners::EntityExtractor', Module.new do
      def extract_entities(**)
        { success: true, entities: [{ type: 'person', name: 'Rejected' }, { type: 'concept', name: 'Uncertain' },
                                    { type: 'concept', name: 'Accepted' }] }
      end
    end)
    allow(runner).to receive(:entity_extractor_available?).and_return(true)
    allow(knowledge_runner).to receive(:handle_ingest) do |**entry|
      knowledge << entry
      case entry[:content]
      when 'concept: Uncertain' then nil
      when 'concept: Accepted' then { success: true }
      else { success: false }
      end
    end

    expect(runner.ingest_api(token: token)).to include(result: include(apollo: { ingested: 0, entities_found: 1 }))
    expect(@db[:teams_projection_claims].where(projection: 'apollo_entity').select_map(:status))
      .to contain_exactly('failed', 'unknown', 'completed')
    expect(@db[:teams_projection_claims].where(projection: 'apollo_observation').select_map(:status)).to eq(['failed'])
    runner.ingest_api(token: token)
    expect(knowledge.map { |entry| entry[:content] }).to contain_exactly(
      'Conversation observations from Jane: The complete plan Final detail',
      'person: Rejected', 'concept: Uncertain', 'concept: Accepted'
    )
    expect(persisted_message).to include(success: true, message: include(raw: message))
  end

  it 'rejects source revocation after the claim and before Memory is called' do
    allow(storage).to receive(:claim_projection).and_wrap_original do |original, **arguments|
      result = original.call(**arguments)
      storage.invalidate_reader(reader_key: arguments[:reader_key])
      result
    end
    runner.ingest_api(token: token)
    expect(traces).to eq([])
    expect(knowledge).to eq([])
  end

  it 'rejects an edited source rather than projecting the stale fetched body' do
    allow(storage).to receive(:claim_projection).and_wrap_original do |original, **arguments|
      result = original.call(**arguments)
      storage.record_response(request_url: '/chats/chat-1/messages/message-1', method: :get,
                              reader_key: arguments[:reader_key], tenant_id: tenant_id, status: 200,
                              body: message.merge('body'                 => { 'content' => 'A newer private revision' },
                                                  'lastModifiedDateTime' => '2026-10-31T13:00:00Z'))
      result
    end
    runner.ingest_api(token: token)
    expect(persisted_message).to include(message: include(body: 'A newer private revision'))
    expect(traces).to eq([])
    expect(knowledge).to eq([])
  end

  it 'does not emit a trace after the accepted token context expires' do
    allow(storage).to receive(:claim_projection).and_wrap_original do |original, **arguments|
      result = original.call(**arguments)
      @db[:teams_reader_contexts].update(expires_at: Time.now - 1)
      result
    end
    expect(runner.ingest_api(token: token)).to include(result: include(source_messages: 1, stored: 0))
    expect(traces).to eq([])
    expect(knowledge).to eq([])
  end

  it 'rechecks process ownership before publishing accumulated observations to Apollo' do
    allow(memory_runner).to receive(:store_trace) do |**trace|
      traces << trace
      allow(Legion::Identity::Process).to receive(:db_principal_id).and_return(99)
      { success: true, trace_id: 'trace-1' }
    end
    runner.ingest_api(token: token)
    expect(traces).to contain_exactly(include(content_payload: 'The complete plan Final detail'))
    expect(knowledge).to eq([])
  end

  it 'reports denied message retrieval without deriving from the error response' do
    statuses['/v1.0/chats/chat-1/messages'] = 403
    responses['/v1.0/chats/chat-1/messages'] = { 'error' => { 'code' => 'Forbidden' } }
    expect(runner.ingest_api(token: token)).to include(result: include(fetch_failures: 1, source_messages: 0))
    expect(@db[:teams_source_messages].all).to eq([])
    expect(storage.reader_context(token_hash: Digest::SHA256.hexdigest(token))).to eq({})
    expect(traces).to eq([])
  end

  it 'propagates a typed throttle to the scheduling actor' do
    throttled = Legion::Extensions::MicrosoftTeams::Errors::Throttled.new(status: 429, retry_after: 30.0, request: '/me/people')
    allow(runner).to receive(:graph_connection).and_raise(throttled)
    expect { runner.ingest_api(token: token) }.to raise_error(throttled)
  end

  context 'when persistence is disabled' do
    let(:persistence_enabled) { false }

    it 'continues source retrieval without pretending a response is durable authorization' do
      expect(runner.ingest_api(token: token)).to include(result: include(source_messages: 1, stored: 0))
      expect(traces).to eq([])
      expect(knowledge).to eq([])
    end
  end
end
