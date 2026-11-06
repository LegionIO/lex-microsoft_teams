# frozen_string_literal: true

require 'spec_helper'
require 'sequel'
require 'sqlite3'
require 'legion/data'

RSpec.describe Legion::Extensions::MicrosoftTeams::Helpers::SessionManager do
  let(:manager) { described_class.new(flush_threshold: 2) }

  it 'retains conversation history when an existing session is retrieved or its prompt is refreshed' do
    manager.get_or_create(conversation_id: 'chat', owner_id: 'owner', mode: :direct)
    manager.add_message(conversation_id: 'chat', role: :user, content: 'remember this exchange')
    manager.get_or_create(conversation_id: 'chat', owner_id: 'owner', mode: :direct)
    manager.refresh_prompt(conversation_id: 'chat')

    expect(manager.recent_messages(conversation_id: 'chat')).to contain_exactly(include(role: :user, content: 'remember this exchange'))
    expect(manager.recent_messages(conversation_id: 'another-chat')).to eq([])
  end

  it 'flushes only after the configured number of completed turns' do
    manager.get_or_create(conversation_id: 'chat', owner_id: 'owner', mode: :direct)
    manager.touch(conversation_id: 'chat')
    expect(manager.should_flush?(conversation_id: 'chat')).to be(false)

    manager.touch(conversation_id: 'chat')

    expect(manager.should_flush?(conversation_id: 'chat')).to be(true)
  end

  it 'expires idle sessions without clearing a recently active conversation' do
    now = Time.now
    allow(Time).to receive(:now).and_return(now)
    manager.get_or_create(conversation_id: 'idle', owner_id: 'owner', mode: :direct)
    allow(Time).to receive(:now).and_return(now + 901)
    manager.get_or_create(conversation_id: 'active', owner_id: 'owner', mode: :direct)
    manager.add_message(conversation_id: 'active', role: :user, content: 'still here')

    expect(manager.flush_idle(timeout: 900)).to eq(['idle'])
    expect(manager.recent_messages(conversation_id: 'active')).to contain_exactly(include(content: 'still here'))

    manager.shutdown
    expect(manager.recent_messages(conversation_id: 'active')).to eq([])
  end

  context 'with durable source evidence and a Memory backend' do
    let(:storage) { Legion::Extensions::MicrosoftTeams::Runners::Storage }
    let(:memory) { double('Memory backend') }
    let(:emitted) { [] }
    let(:reader) { 'verified-reader' }
    let(:path) { '/chats/chat/messages/message' }
    let(:source_root) { File.expand_path('../../../../../lib/legion/extensions/microsoft_teams/data', __dir__) }

    before do
      @db = Sequel.sqlite
      Sequel.extension :migration
      Sequel::Migrator.run(@db, File.join(source_root, 'migrations'))
      allow(Legion::Data).to receive(:connected?).and_return(true)
      allow(Legion::Data::Connection).to receive(:sequel).and_return(@db)
      allow(Legion::Cache).to receive(:connected?).and_return(false)
      stub_const('Legion::Extensions::MicrosoftTeams::Data::Model', Module.new)
      Dir.glob(File.join(source_root, 'models/*.rb')).each { |file| load file }
      allow(Legion::Extensions::MicrosoftTeams::Runners::IdentityDiscovery).to receive(:observe_person)
        .and_return(identity_id: 1, principal_id: 10, display_name: 'Owner', external_id: 'owner')
      stub_const('Legion::Identity::Process', Module.new)
      allow(Legion::Identity::Process).to receive(:db_principal_id).and_return(10)
      stub_const('Legion::Extensions::Agentic::Memory::Trace::Runners::Traces', Module.new)
      allow(manager).to receive(:memory_runner).and_return(memory)
      allow(memory).to receive(:store_trace) do |**trace|
        emitted << trace
        { trace_id: 'stored-trace' }
      end
      storage.record_reader(token_hash: 'a' * 64, reader_key: reader, tenant_id: 'tenant', subject_id: 'owner',
                            subject_kind: 'user', expires_at: Time.now + 300)
      storage.record_response(request_url: 'https://graph.microsoft.com/v1.0/chats/chat', method: :get,
                              reader_key: reader, tenant_id: 'tenant', body: { 'id' => 'chat', 'chatType' => 'oneOnOne' }, status: 200)
      @source_time = Time.now
      @revision = 0
    end

    after { @db.disconnect }

    def capture_turn(content:, add_turn: true)
      @revision += 1
      body = { 'id' => 'message', 'createdDateTime' => @source_time.iso8601,
               'lastModifiedDateTime' => (@source_time + @revision).iso8601,
               'from' => { 'user' => { 'id' => 'owner', 'displayName' => 'Owner' } },
               'body' => { 'contentType' => 'text', 'content' => content } }
      storage.record_response(request_url: "https://graph.microsoft.com/v1.0#{path}", method: :get,
                              reader_key: reader, tenant_id: 'tenant', body: body, status: 200)
      return unless add_turn

      source = storage.source_message(reader_key: reader, source_path: path)
      manager.get_or_create(conversation_id: 'reader:chat', source_conversation_id: 'chat', reader_key: reader,
                            owner_id: 'owner', mode: :direct)
      manager.add_message(conversation_id: 'reader:chat', role: :user, content: content,
                          source_path: source[:source_path], source_version: source[:version])
    end

    it 'publishes current source-linked content once across repeated session flushes' do
      capture_turn(content: 'original exchange')
      expect(manager.persist(conversation_id: 'reader:chat')).to include(success: true, status: 'completed')
      manager.persist(conversation_id: 'reader:chat')

      expect(emitted).to contain_exactly(include(domain_tags: include("reader:#{reader}", "source_path:#{path}")))
      payload = Legion::JSON.load(emitted.first[:content_payload])
      expect(payload[:recent_messages]).to contain_exactly(include(content: 'original exchange', source_path: path))
      expect(@db[:teams_projection_claims].select_map(:status)).to eq(['completed'])
    end

    it 'does not publish old session text after the persisted source changes' do
      capture_turn(content: 'old confidential text')
      capture_turn(content: 'redacted source', add_turn: false)

      manager.persist(conversation_id: 'reader:chat')

      expect(emitted).to eq([])
      expect(storage.source_message(reader_key: reader, source_path: path)).to include(message: include(body: 'redacted source'))
    end

    it 'keeps another account out of process Memory without deleting its durable source' do
      capture_turn(content: 'another account data')
      allow(Legion::Identity::Process).to receive(:db_principal_id).and_return(20)

      manager.persist(conversation_id: 'reader:chat')

      expect(emitted).to eq([])
      expect(storage.source_message(reader_key: reader, source_path: path)).to include(message: include(body: 'another account data'))
    end

    it 'rechecks source revisions after claiming a session and rejects a stale write' do
      capture_turn(content: 'old session text')
      allow(storage).to receive(:claim_projection).and_wrap_original do |original, **arguments|
        claim = original.call(**arguments)
        capture_turn(content: 'revised source text', add_turn: false)
        claim
      end

      manager.persist(conversation_id: 'reader:chat')

      expect(emitted).to eq([])
      expect(@db[:teams_projection_claims].select_map(:status)).to eq(['failed'])
      expect(storage.source_message(reader_key: reader, source_path: path)).to include(message: include(body: 'revised source text'))
    end

    it 'does not complete or replay a rejected session write even when it returns a trace id' do
      capture_turn(content: 'rejected session')
      allow(memory).to receive(:store_trace) do |**trace|
        emitted << trace
        { success: false, trace_id: 'not-accepted' }
      end
      expect(manager.persist(conversation_id: 'reader:chat')).to include(success: false, status: 'failed')
      manager.persist(conversation_id: 'reader:chat')

      expect(emitted.size).to eq(1)
      expect(@db[:teams_projection_claims].select_map(:status)).to eq(['failed'])
      expect(storage.source_message(reader_key: reader, source_path: path)).to include(message: include(body: 'rejected session'))
    end

    it 'records an unacknowledged session result as unknown rather than completing it' do
      capture_turn(content: 'uncertain session')
      allow(memory).to receive(:store_trace).and_return({})
      expect(manager.persist(conversation_id: 'reader:chat')).to include(success: false, status: 'unknown')
      manager.persist(conversation_id: 'reader:chat')

      expect(@db[:teams_projection_claims].select_map(:status)).to eq(['unknown'])
      expect(storage.source_message(reader_key: reader, source_path: path)).to include(message: include(body: 'uncertain session'))
    end

    it 'does not replay a session projection after an uncertain external write' do
      capture_turn(content: 'send once')
      allow(memory).to receive(:store_trace) do |**trace|
        emitted << trace
        raise IOError, 'connection lost after write'
      end

      manager.persist(conversation_id: 'reader:chat')
      manager.persist(conversation_id: 'reader:chat')

      expect(emitted.size).to eq(1)
      expect(@db[:teams_projection_claims].select_map(:status)).to eq(['unknown'])
      expect(storage.source_message(reader_key: reader, source_path: path)).to include(message: include(body: 'send once'))
    end
  end
end
