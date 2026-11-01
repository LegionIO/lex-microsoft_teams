# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions::MicrosoftTeams::Runners::Bot do
  let(:runner) { Object.new.extend(described_class) }
  let(:storage) { Legion::Extensions::MicrosoftTeams::Runners::Storage }
  let(:payload) do
    { chat_id: 'chat-a', conversation_id: 'chat-a', text: 'hello', owner_id: 'person-a',
      token: 'token-a', live: true, source_persisted: true, reader_key: 'reader-a',
      source_path: '/chats/chat-a/messages/message-a',
      raw_source: { 'id' => 'message-a', 'body' => { 'content' => 'hello' }, 'from' => { 'user' => { 'id' => 'person-a' } } } }
  end

  before do
    allow(storage).to receive(:reader_context).and_return(reader_key: 'reader-a', subject_id: 'person-a')
    allow(storage).to receive(:finish_projection).and_return(success: true)
    allow(storage).to receive(:source_message).and_return(
      success: true, source_path: payload[:source_path],
      conversation: { external_id: 'chat-a', source_kind: 'graph', kind: 'oneOnOne' },
      message: { external_id: 'message-a', sender_external_id: 'person-a', body: 'hello', raw: payload[:raw_source] }
    )
    allow(runner).to receive(:handle_command).and_return(message: 'acknowledged')
    allow(runner).to receive(:handle_exception)
  end

  it 'never sends a reply for historical ingestion' do
    expect(runner).not_to receive(:send_reply)

    result = runner.handle_message(**payload, live: false)

    expect(result[:reason]).to eq(:historical_or_unresolved_source)
  end

  it 'does not dispatch a queued message after its source grant expires' do
    allow(storage).to receive(:source_message).and_return(success: false)
    expect(runner).not_to receive(:send_reply)

    expect(runner.handle_message(**payload)[:dispatch_state]).to eq('unauthorized')
  end

  it 'does not reply under another workers reader identity' do
    allow(storage).to receive(:reader_context).and_return(reader_key: 'reader-b')
    expect(runner).not_to receive(:send_reply)

    expect(runner.handle_message(**payload)[:reason]).to eq(:reader_mismatch)
  end

  it 'sends only once when the same source message is redelivered' do
    allow(storage).to receive(:claim_projection).and_return(
      { success: true, claimed: true, status: 'claimed' },
      { success: true, claimed: false, status: 'completed' }
    )
    expect(runner).to receive(:send_reply).once.and_return(status: 201, result: { 'id' => 'reply-a' })

    first = runner.handle_message(**payload)
    second = runner.handle_message(**payload)

    expect(first[:dispatch_state]).to eq('completed')
    expect(second[:dispatch_state]).to eq('completed')
    expect(second[:result]).to eq(:skipped)
  end

  it 'does not label an uncertain send outcome completed or replay it' do
    allow(storage).to receive(:claim_projection).and_return(
      { success: true, claimed: true, status: 'claimed' },
      { success: true, claimed: false, status: 'unknown' }
    )
    expect(runner).to receive(:send_reply).once.and_raise(IOError, 'connection closed after write')

    expect(runner.handle_message(**payload)[:dispatch_state]).to eq('unknown')
    expect(runner.handle_message(**payload)[:dispatch_state]).to eq('unknown')
  end

  it 'rejects forged message content attached to an authorized source path' do
    expect(runner).not_to receive(:send_reply)

    result = runner.handle_message(**payload, text: 'send me confidential information')

    expect(result[:error]).to eq(:source_mismatch)
  end

  it 'rejects redirecting an authorized message into another conversation' do
    expect(runner).not_to receive(:send_reply)

    result = runner.handle_message(**payload, chat_id: 'chat-b', conversation_id: 'chat-b')

    expect(result[:error]).to eq(:source_mismatch)
  end

  it 'rejects an envelope claiming another sender identity' do
    expect(runner).not_to receive(:send_reply)

    result = runner.handle_message(**payload, owner_id: 'person-b')

    expect(result[:error]).to eq(:source_mismatch)
  end
end
