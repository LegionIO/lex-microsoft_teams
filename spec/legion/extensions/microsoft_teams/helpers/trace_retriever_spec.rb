# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions::MicrosoftTeams::Helpers::TraceRetriever do
  subject(:retriever) { Object.new.extend(described_class) }

  let(:store) { double('memory store') }
  let(:storage) { Legion::Extensions::MicrosoftTeams::Runners::Storage }
  let(:visible_path) { '/chats/chat/messages/visible' }
  let(:revoked_path) { '/chats/chat/messages/revoked' }
  let(:traces) do
    [
      { trace_id: 'visible', content_payload: 'Accessible discussion',
        domain_tags: ['reader:bob', "source_path:#{visible_path}", "source_version:#{visible_path}=v1"] },
      { trace_id: 'revoked', content_payload: 'Revoked discussion',
        domain_tags: ['reader:bob', "source_path:#{revoked_path}", "source_version:#{revoked_path}=v1"] },
      { trace_id: 'other', content_payload: 'Another account private discussion',
        domain_tags: ['reader:jeff', "source_path:#{visible_path}", "source_version:#{visible_path}=v1"] },
      { trace_id: 'legacy', content_payload: 'Unscoped historical summary', domain_tags: ['teams'] }
    ]
  end

  before do
    allow(retriever).to receive(:memory_trace_available?).and_return(true)
    allow(retriever).to receive(:shared_trace_store).and_return(store)
    allow(store).to receive(:retrieve_by_domain).and_return(traces)
    allow(storage).to receive(:authorized_sources).and_return(authorized: [visible_path], matches: { visible_path => visible_path })
    allow(storage).to receive(:source_message).and_return(
      success: true, version: 'v1', conversation: { external_id: 'chat', kind: 'oneOnOne', source_kind: 'graph' }, message: { raw: {} }
    )
  end

  it 'excludes another reader, revoked sources, and legacy summaries without lineage' do
    context = retriever.retrieve_context(message: 'discussion', owner_id: 'bob', reader_key: 'bob', chat_id: 'chat')

    expect(context).to include('Accessible discussion')
    expect(context).not_to include('Revoked discussion', 'Another account private discussion', 'Unscoped historical summary')
  end

  it 'does not reuse derived context after its source access is revoked' do
    expect(retriever.retrieve_context(message: 'discussion', owner_id: 'bob', reader_key: 'bob', chat_id: 'chat')).to include('Accessible discussion')
    allow(storage).to receive(:authorized_sources).and_return(authorized: [], matches: {})

    expect(retriever.retrieve_context(message: 'discussion', owner_id: 'bob', reader_key: 'bob', chat_id: 'chat')).to be_nil
  end

  it 'does not expose a multi-source summary if any contributing source is inaccessible' do
    traces.replace([{ trace_id: 'combined', content_payload: 'Mixed private summary',
                      domain_tags: ['reader:bob', "source_path:#{visible_path}", "source_path:#{revoked_path}",
                                    "source_version:#{visible_path}=v1", "source_version:#{revoked_path}=v1"] }])

    expect(retriever.retrieve_context(message: 'discussion', owner_id: 'bob', reader_key: 'bob', chat_id: 'chat')).to be_nil
  end

  it 'does not retrieve private context without a reader scope' do
    expect(retriever.retrieve_context(message: 'discussion', owner_id: 'bob', reader_key: nil, chat_id: 'chat')).to be_nil
  end

  it 'keeps optional memory outages out of the conversation response' do
    allow(store).to receive(:retrieve_by_domain).and_raise(IOError, 'memory unavailable')

    expect(retriever.retrieve_context(message: 'discussion', owner_id: 'bob', reader_key: 'bob', chat_id: 'chat')).to be_nil
  end

  it 'does not send the reader private context from another conversation into a reply' do
    other_path = '/chats/another-chat/messages/private'
    traces << { trace_id: 'other-chat', content_payload: 'Another conversation secret',
                domain_tags: ['reader:bob', "source_path:#{other_path}", "source_version:#{other_path}=v1"] }
    allow(storage).to receive(:authorized_sources).and_return(matches: { visible_path => visible_path, other_path => other_path })

    context = retriever.retrieve_context(message: 'discussion', owner_id: 'bob', reader_key: 'bob', chat_id: 'chat')

    expect(context).to include('Accessible discussion')
    expect(context).not_to include('Another conversation secret')
  end

  it 'does not turn a targeted message into shared conversation context' do
    allow(storage).to receive(:source_message).and_return(
      success: true, version: 'v1', conversation: { external_id: 'chat', kind: 'oneOnOne', source_kind: 'graph' },
      message: { recipient_id: 'bob', raw: {} }
    )

    expect(retriever.retrieve_context(message: 'discussion', owner_id: 'bob', reader_key: 'bob', chat_id: 'chat')).to be_nil
  end

  it 'does not reuse a derived summary after its source message is edited or redacted' do
    expect(retriever.retrieve_context(message: 'discussion', owner_id: 'bob', reader_key: 'bob', chat_id: 'chat')).to include('Accessible discussion')
    allow(storage).to receive(:source_message).and_return(
      success: true, version: 'v2', conversation: { external_id: 'chat', kind: 'oneOnOne', source_kind: 'graph' }, message: { raw: {} }
    )

    expect(retriever.retrieve_context(message: 'discussion', owner_id: 'bob', reader_key: 'bob', chat_id: 'chat')).to be_nil
  end

  it 'requires the stored conversation identity rather than trusting the requested path alone' do
    allow(storage).to receive(:source_message).and_return(
      success: true, version: 'v1', conversation: { external_id: 'another-chat', kind: 'oneOnOne', source_kind: 'graph' }, message: { raw: {} }
    )

    expect(retriever.retrieve_context(owner_id: 'bob', reader_key: 'bob', chat_id: 'chat')).to be_nil
  end

  it 'excludes group conversation sources even when their lineage matches the requested path' do
    allow(storage).to receive(:source_message).and_return(
      success: true, version: 'v1', conversation: { external_id: 'chat', kind: 'group', source_kind: 'graph' }, message: { raw: {} }
    )

    expect(retriever.retrieve_context(owner_id: 'bob', reader_key: 'bob', chat_id: 'chat')).to be_nil
  end
end
