# frozen_string_literal: true

require 'legion/extensions/microsoft_teams/runners/conversations'

RSpec.describe Legion::Extensions::MicrosoftTeams::Runners::Conversations do
  let(:runner) { Object.new.extend(described_class) }
  let(:storage) { Legion::Extensions::MicrosoftTeams::Runners::Storage }
  let(:connection) { instance_double(Faraday::Connection) }
  let(:reader_key) { 'tenant:reader:delegated:chat.read' }
  let(:person) { { identity_id: 7, principal_id: 17, external_id: 'travis-oid', display_name: 'Travis Example', email: 'travis@example.com' } }
  let(:conversation) { { id: 23, external_id: 'chat-one', kind: 'oneOnOne', topic: nil, team_id: nil } }
  let(:fresh_coverage) { { complete: true, stale: false, next_link: nil } }
  let(:messages) do
    [
      { source_id: 'source-old', external_id: 'old', sender_identity_id: 7, sender_name: 'Travis Example',
        body: 'Earlier question', created_at: '2026-10-28T10:00:00Z', modified_at: '2026-10-31T23:00:00Z',
        conversation_id: 23, source_link: 'https://teams.microsoft.com/l/message/chat-one/old' },
      { source_id: 'source-reply', external_id: 'reply', sender_identity_id: 8, sender_name: 'Reader',
        body: 'The answer', created_at: '2026-10-30T10:01:00Z', reply_to_id: 'question',
        conversation_id: 23, source_link: 'https://teams.microsoft.com/l/message/chat-one/reply' },
      { source_id: 'source-question', external_id: 'question', sender_identity_id: 7, sender_name: 'Travis Example',
        body: 'Current question', created_at: '2026-10-30T10:00:00Z',
        conversation_id: 23, source_link: 'https://teams.microsoft.com/l/message/chat-one/question' }
    ]
  end

  def graph_response(body:, status: 200)
    instance_double(Faraday::Response, status: status, body: body)
  end

  before do
    allow(runner).to receive(:settings).and_return(store: { max_pages: 2, max_messages: 200 })
    allow(runner).to receive(:graph_connection).and_return(connection)
    allow(connection).to receive(:headers).and_return('Authorization' => 'Bearer reader-token')
    allow(connection).to receive(:get).with('me').and_return(graph_response(body: { 'id' => 'reader-oid' }))
    allow(storage).to receive(:reader_context).with(token_hash: Digest::SHA256.hexdigest('reader-token'))
                                              .and_return(reader_key: reader_key, tenant_id: 'tenant')
    allow(storage).to receive(:find_people).with(reader_key: reader_key, query: 'Travis').and_return(people: [person], complete: true)
    allow(storage).to receive(:find_conversations).with(reader_key: reader_key, identity_id: 7).and_return(conversations: [conversation])
    allow(storage).to receive(:read_messages).with(reader_key: reader_key, conversation_id: 23, limit: 200)
                                             .and_return(messages: messages, coverage: fresh_coverage)
    allow(storage).to receive(:record_sync).and_return(success: true)
    allow(storage).to receive(:invalidate_reader).and_return(success: true)
  end

  describe '#get_recent_conversation' do
    it 'returns the actual latest source exchange and both speakers, not a recent reaction to an old message' do
      result = runner.get_recent_conversation(person: 'Travis', token: 'reader-token', limit: 2)

      expect(result[:status]).to eq(:ok)
      expect(result[:messages].map { |message| message[:body] }).to eq(['Current question', 'The answer'])
      expect(result[:messages].map { |message| message[:sender_identity_id] }).to eq([7, 8])
      expect(result[:sources].map { |source| source[:external_id] }).to eq(%w[question reply])
      expect(connection).to have_received(:get).once
    end

    it 'uses the bearer token already configured on the connection when no per-call token is supplied' do
      result = runner.get_recent_conversation(person: 'Travis')

      expect(result[:status]).to eq(:ok)
      expect(result[:messages].map { |message| message[:body] }).to include('Current question', 'The answer')
    end

    it 'keeps an older reply ancestor as context when the recent-message limit excludes the other speaker' do
      result = runner.get_recent_conversation(person: 'Travis', token: 'reader-token', limit: 1)

      expect(result[:messages].map { |message| message[:external_id] }).to eq(['reply'])
      expect(result[:context].map { |message| message[:external_id] }).to eq(['question'])
      expect(result[:coverage][:both_speakers]).to be(true)
    end

    it 'does not choose the first candidate when two accessible people share a name' do
      other_person = person.merge(identity_id: 9, principal_id: 19, email: 'travis.other@example.com')
      allow(storage).to receive(:find_people).and_return(people: [person, other_person], complete: true)
      allow(storage).to receive(:find_conversations).with(reader_key: reader_key, identity_id: 9)
                                                    .and_return(conversations: [conversation.merge(id: 24, topic: 'Other Travis')])

      result = runner.get_recent_conversation(person: 'Travis', token: 'reader-token')

      expect(result[:status]).to eq(:ambiguous)
      expect(result[:candidates].map { |candidate| candidate[:email] }).to contain_exactly('travis@example.com', 'travis.other@example.com')
      expect(result[:candidates].last[:conversations].first[:topic]).to eq('Other Travis')
      expect(result).not_to have_key(:messages)
    end

    it 'does not invent uniqueness when a directory page limit leaves another page unread' do
      allow(runner).to receive(:settings).and_return(store: { max_pages: 1, max_messages: 200 })
      allow(storage).to receive(:find_people).and_return(people: [person], complete: false)
      cursor = 'https://graph.microsoft.com/v1.0/me/chats?$skiptoken=opaque'
      allow(connection).to receive(:get).with('me/chats', { '$top' => 50 })
                                        .and_return(graph_response(body: { 'value' => [{ 'id' => 'chat-one' }], '@odata.nextLink' => cursor }))
      allow(connection).to receive(:get).with('chats/chat-one/members', {})
                                        .and_return(graph_response(body: { 'value' => [{ 'userId' => 'travis-oid' }] }))

      result = runner.get_recent_conversation(person: 'Travis', token: 'reader-token')

      expect(result[:status]).to eq(:incomplete)
      expect(result[:candidates].map { |candidate| candidate[:email] }).to eq(['travis@example.com'])
      expect(result[:coverage][:resources].first[:next_link]).to eq(cursor)
      expect(result).not_to have_key(:conversation)
    end

    it 'returns an access failure instead of stale stored conversations after a membership denial' do
      allow(storage).to receive(:find_people).and_return(people: [person], complete: false)
      allow(connection).to receive(:get).with('me/chats', { '$top' => 50 })
                                        .and_return(graph_response(body: { 'value' => [{ 'id' => 'chat-one' }] }))
      allow(connection).to receive(:get).with('chats/chat-one/members', {})
                                        .and_return(graph_response(status: 403, body: { 'error' => { 'code' => 'Forbidden' } }))

      result = runner.get_recent_conversation(person: 'Travis', token: 'reader-token')

      expect(result[:status]).to eq(:access_denied)
      expect(result).not_to have_key(:messages)
      expect(result[:coverage][:complete]).to be(false)
    end

    it 'keeps a failed continuation explicit rather than treating a partial history as complete' do
      cursor = 'https://graph.microsoft.com/v1.0/chats/chat-one/messages?$skiptoken=page2'
      allow(storage).to receive(:read_messages).and_return(messages: messages, coverage: { complete: false, stale: true })
      allow(connection).to receive(:get).with('chats/chat-one/messages', { '$top' => 50, '$orderby' => 'createdDateTime desc' })
                                        .and_return(graph_response(body: { 'value' => [{ 'id' => 'reply' }], '@odata.nextLink' => cursor }))
      allow(connection).to receive(:get).with(cursor).and_return(graph_response(status: 503, body: { 'error' => { 'code' => 'ServiceUnavailable' } }))

      result = runner.get_recent_conversation(person: 'Travis', token: 'reader-token')

      expect(result[:status]).to eq(:incomplete)
      expect(result[:messages].last[:external_id]).to eq('reply')
      expect(result[:coverage][:conversations].first[:resources].first).to include(error: :graph_error, next_link: cursor)
    end

    it 'distinguishes a bounded latest window from a fully downloaded history' do
      cursor = 'https://graph.microsoft.com/v1.0/chats/chat-one/messages?$skiptoken=older'
      allow(runner).to receive(:settings).and_return(store: { max_pages: 1, max_messages: 200 })
      allow(storage).to receive(:read_messages).and_return(messages: messages, coverage: { complete: false, stale: false })
      allow(connection).to receive(:get).with('chats/chat-one/messages', { '$top' => 50, '$orderby' => 'createdDateTime desc' })
                                        .and_return(graph_response(body: { 'value' => [{ 'id' => 'reply' }], '@odata.nextLink' => cursor }))

      result = runner.get_recent_conversation(person: 'Travis', token: 'reader-token')

      expect(result[:status]).to eq(:ok)
      expect(result[:coverage][:history_complete]).to be(false)
      expect(result[:coverage][:conversations].first[:latest_complete]).to be(true)
    end

    it 'selects conversations only from the requested scope' do
      group = conversation.merge(id: 24, external_id: 'group-one', kind: 'group')
      allow(storage).to receive(:find_conversations).and_return(conversations: [conversation, group])
      allow(storage).to receive(:read_messages).with(reader_key: reader_key, conversation_id: 24, limit: 200)
                                               .and_return(messages: [messages.first.merge(created_at: '2026-10-31T12:00:00Z')], coverage: fresh_coverage)

      direct = runner.get_recent_conversation(person: 'Travis', token: 'reader-token')
      grouped = runner.get_recent_conversation(person: 'Travis', token: 'reader-token', scope: 'group')

      expect(direct[:conversation][:external_id]).to eq('chat-one')
      expect(grouped[:conversation][:external_id]).to eq('group-one')
    end

    it 'selects the newest source exchange across multiple direct conversations' do
      newer = conversation.merge(id: 24, external_id: 'newer-chat')
      allow(storage).to receive(:find_conversations).and_return(conversations: [conversation, newer])
      allow(storage).to receive(:read_messages).with(reader_key: reader_key, conversation_id: 24, limit: 200)
                                               .and_return(messages: [messages.first.merge(created_at: '2026-10-31T12:00:00Z', modified_at: nil)],
                                                           coverage: fresh_coverage)

      result = runner.get_recent_conversation(person: 'Travis', token: 'reader-token')

      expect(result[:conversation][:external_id]).to eq('newer-chat')
      expect(result[:coverage][:exchange_status]).to eq(:one_sided)
    end

    it 'discloses an incomplete exchange when a bounded source window contains only one speaker' do
      cursor = 'https://graph.microsoft.com/v1.0/chats/chat-one/messages?$skiptoken=older'
      allow(runner).to receive(:settings).and_return(store: { max_pages: 1, max_messages: 200 })
      allow(storage).to receive(:read_messages).and_return(messages: [messages.last], coverage: { complete: false, stale: false })
      allow(connection).to receive(:get).with('chats/chat-one/messages', { '$top' => 50, '$orderby' => 'createdDateTime desc' })
                                        .and_return(graph_response(body: { 'value' => [{ 'id' => 'question' }], '@odata.nextLink' => cursor }))

      result = runner.get_recent_conversation(person: 'Travis', token: 'reader-token')

      expect(result[:status]).to eq(:incomplete)
      expect(result[:coverage][:exchange_status]).to eq(:incomplete)
      expect(result[:coverage][:both_speakers]).to be(false)
      expect(result[:messages].first[:body]).to eq('Current question')
    end

    it 'uses the effective token reader for both participant lookup and source-message reads' do
      other_key = 'tenant:other-reader:delegated:chat.read'
      other_connection = instance_double(Faraday::Connection)
      allow(other_connection).to receive(:headers).and_return('Authorization' => 'Bearer other-token')
      allow(runner).to receive(:graph_connection).with(token: 'other-token', refresh: false).and_return(other_connection)
      allow(other_connection).to receive(:get).with('me').and_return(graph_response(body: { 'id' => 'other-reader-oid' }))
      allow(storage).to receive(:reader_context).with(token_hash: Digest::SHA256.hexdigest('other-token')).and_return(reader_key: other_key)
      allow(storage).to receive(:find_people).with(reader_key: other_key, query: 'Travis').and_return(people: [person], complete: true)
      allow(storage).to receive(:find_conversations).with(reader_key: other_key, identity_id: 7)
                                                    .and_return(conversations: [conversation.merge(id: 99, external_id: 'other-private-chat')])
      allow(storage).to receive(:read_messages).with(reader_key: other_key, conversation_id: 99, limit: 200)
                                               .and_return(messages: [messages.first.merge(body: 'Other reader only')], coverage: fresh_coverage)

      first = runner.get_recent_conversation(person: 'Travis', token: 'reader-token')
      second = runner.get_recent_conversation(person: 'Travis', token: 'other-token')

      expect(first[:conversation][:external_id]).to eq('chat-one')
      expect(first[:messages].map { |message| message[:body] }).not_to include('Other reader only')
      expect(second[:conversation][:external_id]).to eq('other-private-chat')
      expect(second[:messages].first[:body]).to eq('Other reader only')
    end

    it 'does not return a stored answer when the delegated reader is rejected by Microsoft' do
      allow(connection).to receive(:get).with('me').and_return(graph_response(status: 401, body: { 'error' => { 'code' => 'InvalidAuthenticationToken' } }))

      result = runner.get_recent_conversation(person: 'Travis', token: 'reader-token')

      expect(result[:status]).to eq(:authentication_required)
      expect(result).not_to have_key(:messages)
    end

    it 'returns a channel thread rather than mixing unrelated channel discussions' do
      channel = conversation.merge(id: 25, external_id: 'channel-one', team_id: 'team-one', kind: 'channel')
      allow(storage).to receive(:find_conversations).and_return(conversations: [channel])
      allow(connection).to receive(:get).with('me/chats', { '$top' => 50 }).and_return(graph_response(body: { 'value' => [] }))
      allow(connection).to receive(:get).with('me/joinedTeams', {}).and_return(graph_response(body: { 'value' => [{ 'id' => 'team-one' }] }))
      allow(connection).to receive(:get).with('teams/team-one/allChannels', {}).and_return(graph_response(body: { 'value' => [{ 'id' => 'channel-one' }] }))
      allow(connection).to receive(:get).with('teams/team-one/channels/channel-one/allMembers', {})
                                        .and_return(graph_response(body: { 'value' => [{ 'userId' => 'travis-oid' }] }))
      channel_messages = messages.map { |message| message.merge(conversation_id: 25) }
      allow(storage).to receive(:read_messages).with(reader_key: reader_key, conversation_id: 25, limit: 200)
                                               .and_return({ messages: channel_messages.reject { |message| message[:reply_to_id] },
                                                             coverage: { complete: false, stale: false, roots_complete: true, replies_complete: false } },
                                                           { messages: channel_messages, coverage: fresh_coverage })
      path = 'teams/team-one/channels/channel-one/messages'
      allow(connection).to receive(:get).with(path, { '$top' => 50 })
                                        .and_return(graph_response(body: { 'value' => [{ 'id' => 'old' }, { 'id' => 'question' }] }))
      allow(connection).to receive(:get).with("#{path}/old/replies", { '$top' => 50 })
                                        .and_return(graph_response(body: { 'value' => [] }))
      allow(connection).to receive(:get).with("#{path}/question/replies", { '$top' => 50 })
                                        .and_return(graph_response(body: { 'value' => [{ 'id' => 'reply' }] }))

      result = runner.get_recent_conversation(person: 'Travis', token: 'reader-token', scope: 'channel')

      expect(result[:status]).to eq(:ok)
      expect(result[:messages].map { |message| message[:external_id] }).to eq(%w[question reply])
      expect(result[:messages].map { |message| message[:sender_identity_id] }).to eq([7, 8])
      expect(result[:sources].map { |source| source[:external_id] }).not_to include('old')
    end

    it 'keeps transcript speaker labels unresolved instead of treating meeting attendance as proof of speech' do
      meeting = conversation.merge(kind: 'meeting')
      allow(storage).to receive(:find_conversations).and_return(conversations: [meeting])
      artifact = { id: 51, kind: 'transcript', external_id: 'transcript-one', conversation_id: 23,
                   body: 'WEBVTT', source_link: 'https://graph.microsoft.com/v1.0/me/onlineMeetings/meeting-one/transcripts/transcript-one/content',
                   representation_key: 'text/vtt' }
      metadata = artifact.merge(id: 52, body: { 'id' => 'transcript-one' }, representation_key: '')
      allow(storage).to receive(:read_resources).with(reader_key: reader_key, conversation_id: 23, kind: 'transcript')
                                                .and_return(resources: [artifact, metadata], coverage: fresh_coverage)
      allow(storage).to receive(:read_transcript_segments).with(reader_key: reader_key, artifact_id: 51, representation_key: 'text/vtt')
                                                          .and_return(format_supported: true,
                                                                      segments:         [{ ordinal: 1, speaker: 'Travis', speaker_identity_id: nil,
                                                                               content: 'Meeting discussion', start_ms: 1000, end_ms: 2000 }])
      allow(storage).to receive(:read_transcript_segments).with(reader_key: reader_key, artifact_id: 52, representation_key: '')
                                                          .and_return(format_supported: false, segments: [])

      result = runner.get_recent_conversation(person: 'Travis', token: 'reader-token', scope: 'meeting')

      expect(result[:selection_basis]).to eq(:latest_chat_message)
      expect(result[:status]).to eq(:ok)
      expect(result[:meeting_context].first[:coverage][:text_complete]).to be(true)
      expect(result[:coverage][:source_types]).to eq(%i[chat_message meeting_transcript])
      expect(result[:meeting_context].first[:person_speech_verified]).to be(false)
      utterance = result[:meeting_context].first[:artifacts].first[:utterances].first
      expect(utterance).to include(speaker: 'Travis', speaker_identity_id: nil, content: 'Meeting discussion')
    end

    it 'replaces incomplete meeting coverage after the first successful transcript fill' do
      allow(storage).to receive(:find_conversations).and_return(conversations: [conversation.merge(kind: 'meeting')])
      path = 'me/onlineMeetings/meeting-one/transcripts'
      artifact = { id: 51, kind: 'transcript', external_id: 'transcript-one', conversation_id: 23,
                   body: 'WEBVTT', representation_key: 'text/vtt' }
      initial = { complete: false, stale: true, resources: [{ resource_path: path, complete: false, stale: true }] }
      allow(storage).to receive(:read_resources).with(reader_key: reader_key, conversation_id: 23, kind: 'transcript')
                                                .and_return({ resources: [], coverage: initial }, { resources: [artifact], coverage: fresh_coverage })
      allow(storage).to receive(:read_resources).with(reader_key: reader_key, conversation_id: 23, kind: 'meeting')
                                                .and_return(resources: [{ external_id: 'meeting-one' }])
      allow(connection).to receive(:get).with(path, { '$top' => 50 })
                                        .and_return(graph_response(body: { 'value' => [{ 'id' => 'transcript-one' }] }))
      allow(connection).to receive(:get).with("#{path}/transcript-one/content").and_return(graph_response(body: 'WEBVTT'))
      allow(storage).to receive(:read_transcript_segments).with(reader_key: reader_key, artifact_id: 51, representation_key: 'text/vtt')
                                                          .and_return(format_supported: true,
                                                                      segments:         [{ speaker: 'Travis', speaker_identity_id: nil,
content: 'First fill' }])

      result = runner.get_recent_conversation(person: 'Travis', token: 'reader-token', scope: 'meeting')

      expect(result[:status]).to eq(:ok)
      expect(result[:meeting_context].first[:coverage]).to include(complete: true, text_complete: true)
      expect(result[:meeting_context].first[:artifacts].first[:utterances]).to include(include(content: 'First fill'))
    end

    it 'discloses missing spoken coverage even when meeting-chat coverage is complete' do
      allow(storage).to receive(:find_conversations).and_return(conversations: [conversation.merge(kind: 'meeting')])
      allow(storage).to receive(:read_resources).with(reader_key: reader_key, conversation_id: 23, kind: 'transcript')
                                                .and_return(resources: [], coverage: { complete: false, stale: true })
      allow(storage).to receive(:read_resources).with(reader_key: reader_key, conversation_id: 23, kind: 'meeting')
                                                .and_return(resources: [], coverage: { complete: false, stale: true })
      allow(connection).to receive(:get).with('chats/chat-one').and_return(graph_response(body: { 'id' => 'chat-one', 'chatType' => 'meeting' }))

      result = runner.get_recent_conversation(person: 'Travis', token: 'reader-token', scope: 'meeting')

      expect(result[:status]).to eq(:incomplete)
      expect(result[:coverage][:chat_complete]).to be(true)
      expect(result[:meeting_context].first[:coverage]).to include(complete: false, reason: :meeting_link_unavailable)
      expect(result[:messages].last[:body]).to eq('The answer')
    end

    it 'does not treat an unsupported transcript representation as a complete empty spoken record' do
      allow(storage).to receive(:find_conversations).and_return(conversations: [conversation.merge(kind: 'meeting')])
      artifact = { id: 51, kind: 'transcript', external_id: 'transcript-one', conversation_id: 23,
                   content_type: 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
                   representation_key: 'docx', body: 'binary-content' }
      allow(storage).to receive(:read_resources).with(reader_key: reader_key, conversation_id: 23, kind: 'transcript')
                                                .and_return(resources: [artifact], coverage: fresh_coverage)
      allow(storage).to receive(:read_transcript_segments).with(reader_key: reader_key, artifact_id: 51, representation_key: 'docx')
                                                          .and_return(format_supported: false, segments: [])

      result = runner.get_recent_conversation(person: 'Travis', token: 'reader-token', scope: 'meeting')

      expect(result[:status]).to eq(:incomplete)
      expect(result[:meeting_context].first[:coverage]).to include(complete: false, text_complete: false)
      expect(result[:meeting_context].first[:artifacts].first[:format_supported]).to be(false)
    end

    it 'distinguishes an authoritatively empty transcript collection from unsupported transcript content' do
      allow(storage).to receive(:find_conversations).and_return(conversations: [conversation.merge(kind: 'meeting')])
      allow(storage).to receive(:read_resources).with(reader_key: reader_key, conversation_id: 23, kind: 'transcript')
                                                .and_return(resources: [], coverage: fresh_coverage)

      result = runner.get_recent_conversation(person: 'Travis', token: 'reader-token', scope: 'meeting')

      expect(result[:status]).to eq(:ok)
      expect(result[:meeting_context].first[:artifacts]).to eq([])
      expect(result[:meeting_context].first[:coverage]).to include(complete: true, text_complete: true)
      expect(result[:meeting_context].first[:person_speech_verified]).to be(false)
    end
  end
end
