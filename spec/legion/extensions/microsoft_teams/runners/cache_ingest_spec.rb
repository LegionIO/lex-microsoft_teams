# frozen_string_literal: true

require 'spec_helper'
require 'sequel'
require 'sqlite3'
require 'legion/data'

RSpec.describe Legion::Extensions::MicrosoftTeams::Runners::CacheIngest do
  let(:runner) { Object.new.extend(described_class) }
  let(:storage) { Legion::Extensions::MicrosoftTeams::Runners::Storage }
  let(:reader_key) { 'verified-local-account' }
  let(:tenant_id) { '11111111-1111-1111-1111-111111111111' }
  let(:owner_id) { '22222222-2222-2222-2222-222222222222' }
  let(:memory_runner) { double('memory_runner') }
  let(:traces) { [] }
  let(:verified_owner) { true }
  let(:message) do
    Legion::Extensions::MicrosoftTeams::LocalCache::Extractor::Message.new(
      content: '<b>The complete plan</b><br>Final detail', sender: 'Jane', sender_id: "8:orgid:#{owner_id}",
      message_id: 'message-1', thread_id: 'chat-1', thread_type: 'chat', compose_time: '2026-10-30T12:00:00Z',
      source_record_key: 'cache-record-1', source_sequence: 1,
      raw_source: { 'attachments' => [{ 'id' => 'attachment-1', 'content' => 'Original card payload' }] }
    )
  end
  let(:messages) { [message] }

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
    allow(memory_runner).to receive(:store_trace) { |**trace|
      traces << trace
      { success: true, trace_id: traces.length }
    }
    allow(runner).to receive(:memory_runner).and_return(memory_runner)
    allow(runner).to receive(:flush_trace_store)
    extractor = instance_double(Legion::Extensions::MicrosoftTeams::LocalCache::Extractor, available?: true)
    allow(extractor).to receive(:extract).with(since: nil, skip_bots: false).and_return(messages)
    allow(Legion::Extensions::MicrosoftTeams::LocalCache::Extractor).to receive(:new).and_return(extractor)
    if verified_owner
      storage.record_reader(token_hash: Digest::SHA256.hexdigest('accepted-account-token'), reader_key: reader_key,
                            tenant_id: tenant_id, subject_id: owner_id, subject_kind: 'user', expires_at: Time.now + 300)
    end
  end

  after { @db.disconnect }

  def persisted_message
    storage.source_message(reader_key: reader_key, source_path: '/local/chats/chat-1/messages/message-1')
  end

  it 'persists the entire local payload before projecting current reader-specific lineage' do
    allow(memory_runner).to receive(:store_trace) do |**trace|
      expect(persisted_message).to include(success: true, message: include(body: message.content))
      traces << trace
      { success: true, trace_id: 'trace-1' }
    end
    expect(runner.ingest_cache(reader_key: reader_key, tenant_id: tenant_id)).to include(result: include(stored: 1, projected: 1))
    source = persisted_message
    expect(source.dig(:message, :raw, 'localSource', 'raw_source')).to eq(message.raw_source)
    expect(traces).to contain_exactly(include(content_payload: 'The complete plan Final detail', domain_tags: include(
      "reader:#{reader_key}", "source_path:#{source[:source_path]}", "source_version:#{source[:source_path]}=#{source[:version]}"
    )))
  end

  it 'persists bot messages while excluding them only from cognitive projection' do
    message.sender_id = '28:bot-1'
    runner.ingest_cache(reader_key: reader_key, skip_bots: true)
    expect(persisted_message).to include(success: true, message: include(body: message.content))
    expect(traces).to eq([])
  end

  it 'preserves local sources when optional Memory is absent' do
    hide_const('Legion::Extensions::Agentic::Memory::Trace::Runners::Traces')
    expect(runner.ingest_cache(reader_key: reader_key)).to include(result: include(stored: 1, projected: 0))
    expect(persisted_message).to include(success: true, message: include(body: message.content))
    expect(traces).to eq([])
  end

  it 'never treats an explicit local reader key as proof of process ownership' do
    allow(Legion::Identity::Process).to receive(:db_principal_id).and_return(99)
    expect(runner.ingest_cache(reader_key: reader_key)).to include(result: include(stored: 1, projected: 0))
    expect(persisted_message).to include(success: true, message: include(body: message.content))
    expect(traces).to eq([])
  end

  it 'does not emit a trace after persisted reader authorization expires' do
    allow(storage).to receive(:claim_projection).and_wrap_original do |original, **arguments|
      result = original.call(**arguments)
      @db[:teams_reader_contexts].update(expires_at: Time.now - 1)
      result
    end
    runner.ingest_cache(reader_key: reader_key)
    expect(persisted_message).to include(success: true, message: include(body: message.content))
    expect(traces).to eq([])
  end

  it 'rejects local evidence edited between its projection claim and the external write' do
    allow(storage).to receive(:claim_projection).and_wrap_original do |original, **arguments|
      result = original.call(**arguments)
      storage.record_local_messages(reader_key: reader_key, tenant_id: tenant_id,
                                    messages: [message.to_h.merge(content: 'A newer private revision', source_sequence: 2,
                                                                  edited_time: '2026-10-31T13:00:00Z')])
      result
    end
    runner.ingest_cache(reader_key: reader_key, tenant_id: tenant_id)
    expect(persisted_message).to include(message: include(body: 'A newer private revision'))
    expect(traces).to eq([])
  end

  it 'does not derive a stale extracted snapshot from a newer durable local message' do
    storage.record_local_messages(reader_key: reader_key, tenant_id: tenant_id,
                                  messages: [message.to_h.merge(content: 'A newer private revision', source_sequence: 2,
                                                                edited_time: '2026-10-31T13:00:00Z')])
    runner.ingest_cache(reader_key: reader_key, tenant_id: tenant_id)
    expect(persisted_message).to include(message: include(body: 'A newer private revision'))
    expect(traces).to eq([])
  end

  it 'retains all raw records and never replays a Memory write with unknown outcome' do
    messages << message.dup.tap { |copy| copy.message_id = 'message-2' }
    attempts = 0
    allow(memory_runner).to receive(:store_trace) do
      attempts += 1
      raise IOError, 'Memory unavailable'
    end
    2.times { runner.ingest_cache(reader_key: reader_key) }
    expect(attempts).to eq(2)
    expect(persisted_message).to include(success: true, message: include(body: message.content))
    expect(storage.source_message(reader_key: reader_key, source_path: '/local/chats/chat-1/messages/message-2'))
      .to include(success: true, message: include(body: message.content))
    expect(@db[:teams_projection_claims].select_map(:status)).to eq(%w[unknown unknown])
  end

  it 'keeps raw sources while distinguishing rejected, uncertain, and acknowledged Memory writes' do
    messages << message.dup.tap { |copy| copy.message_id = 'message-2' }
    messages << message.dup.tap { |copy| copy.message_id = 'message-3' }
    outcomes = [{ success: false, trace_id: 'rejected' }, nil, { trace_id: 'accepted' }]
    attempts = 0
    allow(memory_runner).to receive(:store_trace) {
      attempts += 1
      outcomes.shift
    }

    expect(runner.ingest_cache(reader_key: reader_key)).to include(result: include(stored: 3, projected: 1, skipped: 2))
    expect(@db[:teams_projection_claims].order(:source_key).select_map(:status)).to eq(%w[failed unknown completed])
    expect(persisted_message).to include(success: true, message: include(body: message.content))
    expect(runner.ingest_cache(reader_key: reader_key)).to include(result: include(projected: 0))
    expect(attempts).to eq(3)

    message.content = 'The revised complete plan'
    message.source_sequence = 2
    message.edited_time = '2026-10-31T13:00:00Z'
    outcomes << { trace_id: 'accepted-revision' }
    expect(runner.ingest_cache(reader_key: reader_key)).to include(result: include(projected: 1))
    expect(@db[:teams_projection_claims].select_map(:status)).to contain_exactly('failed', 'unknown', 'completed', 'completed')
    expect(persisted_message).to include(message: include(body: 'The revised complete plan'))
  end

  context 'without a persisted verified local owner' do
    let(:verified_owner) { false }

    it 'keeps full durable local data without projecting it into the current process' do
      expect(runner.ingest_cache(reader_key: reader_key)).to include(result: include(stored: 1, projected: 0))
      expect(persisted_message).to include(success: true, message: include(body: message.content))
      expect(persisted_message.dig(:message, :raw, 'localSource', 'raw_source')).to eq(message.raw_source)
      expect(traces).to eq([])
    end
  end
end
