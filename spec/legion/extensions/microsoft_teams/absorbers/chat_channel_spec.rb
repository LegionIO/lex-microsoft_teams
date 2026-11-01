# frozen_string_literal: true

require 'spec_helper'
require 'sequel'
require 'sqlite3'
require 'legion/data'

[Legion::Extensions::MicrosoftTeams::Absorbers::Chat, Legion::Extensions::MicrosoftTeams::Absorbers::Channel].each do |absorber_class|
  RSpec.describe absorber_class do
    let(:absorber) { described_class.new }
    let(:channel) { described_class == Legion::Extensions::MicrosoftTeams::Absorbers::Channel }
    let(:storage) { Legion::Extensions::MicrosoftTeams::Runners::Storage }
    let(:reader_key) { 'tenant:owner:delegated:messages.read' }
    let(:token) { 'source-reader-token' }
    let(:chat_id) { '19:chat@thread.v2' }
    let(:path) { channel ? '/teams/team-1/channels/channel-1' : "/chats/#{URI.encode_uri_component(chat_id)}" }
    let(:url) do
      channel ? 'https://teams.microsoft.com/l/channel/channel-1/General?groupId=team-1' : "https://teams.microsoft.com/l/chat/#{chat_id}"
    end
    let(:message_path) { "#{path}/messages/root-1" }
    let(:reply_path) { channel ? "#{message_path}/replies/reply-1" : "#{path}/messages/reply-1" }
    let(:message) do
      { 'id' => 'root-1', 'messageType' => 'message', 'createdDateTime' => '2026-10-01T12:00:00Z',
        'lastModifiedDateTime' => '2026-10-01T12:00:00Z',
        'body' => { 'contentType' => 'html', 'content' => '<p>Keep <b>all</b> content &amp; context.</p>' },
        'from' => { 'user' => { 'id' => 'person-1', 'displayName' => 'Shared Name' } },
        'mentions' => [{ 'id' => 0, 'mentionText' => 'Shared Name' }],
        'attachments' => [{ 'id' => 'card-1', 'content' => '{"evidence":"full card"}' }] }
    end
    let(:reply) do
      { 'id' => 'reply-1', 'replyToId' => 'root-1', 'messageType' => 'message',
        'createdDateTime' => '2026-10-01T12:01:00Z', 'body' => { 'content' => 'Final supporting detail.' },
        'from' => { 'user' => { 'id' => 'person-2', 'displayName' => 'Shared Name' } } }
    end
    let(:members) do
      { 'value' => [{ 'id' => 'membership-1', 'userId' => 'person-1', 'displayName' => 'Shared Name' },
                    { 'id' => 'membership-2', 'userId' => 'person-2', 'displayName' => 'Shared Name' }] }
    end
    let(:metadata_runner) { double('metadata_runner') }
    let(:message_runner) { double('message_runner') }
    let(:published) { [] }
    let(:thread_type) { channel ? 'teams_channel_thread' : 'teams_chat_thread' }
    let(:member_type) { channel ? 'teams_channel_members' : 'teams_chat_participants' }

    before do
      @db = Sequel.sqlite
      Sequel.extension :migration
      source_root = File.expand_path('../../../../../lib/legion/extensions/microsoft_teams/data', __dir__)
      Sequel::Migrator.run(@db, File.join(source_root, 'migrations'))
      allow(Legion::Data).to receive(:connected?).and_return(true)
      allow(Legion::Data::Connection).to receive(:sequel).and_return(@db)
      allow(Legion::Cache).to receive(:connected?).and_return(false)
      stub_const('Legion::Extensions::MicrosoftTeams::Data::Model', Module.new)
      Dir.glob(File.join(source_root, 'models/*.rb')).each { |file| load file }
      allow(Legion::Extensions::MicrosoftTeams::Runners::IdentityDiscovery).to receive(:observe_person)
        .and_return(identity_id: 7, principal_id: 17)
      stub_const('Legion::Identity::Process', double('process_identity', db_principal_id: 17))
      storage.record_reader(token_hash: Digest::SHA256.hexdigest(token), reader_key: reader_key,
                            tenant_id: 'tenant', subject_id: 'owner', subject_kind: 'user', expires_at: Time.now + 300)

      if channel
        allow(absorber).to receive(:channels_runner).and_return(metadata_runner)
        allow(absorber).to receive(:channel_messages_runner).and_return(message_runner)
        allow(metadata_runner).to receive(:get_channel).and_return(result: { 'id' => 'channel-1', 'displayName' => 'General' })
        allow(metadata_runner).to receive(:list_channel_members).and_return(result: members)
        allow(message_runner).to receive(:list_channel_messages).and_return(result: { 'value' => [message] })
        allow(message_runner).to receive(:get_channel_message).and_return(result: message)
        allow(message_runner).to receive(:list_channel_message_replies).and_return(result: { 'value' => [reply] })
      else
        allow(absorber).to receive(:chats_runner).and_return(metadata_runner)
        allow(absorber).to receive(:messages_runner).and_return(message_runner)
        allow(metadata_runner).to receive(:get_chat).and_return(result: { 'id' => chat_id, 'chatType' => 'group' })
        allow(metadata_runner).to receive(:list_chat_members).and_return(result: members)
        allow(message_runner).to receive(:list_chat_messages).and_return(result: { 'value' => [message] })
        allow(message_runner).to receive(:list_message_replies).and_return(result: { 'value' => [reply] })
      end
      allow(absorber).to receive(:absorb_to_knowledge) do |**payload|
        published << payload
        { success: true }
      end
      allow(absorber).to receive(:absorb_raw) do |**payload|
        published << payload
        { success: true }
      end
      persist(path: message_path, body: message)
      persist(path: reply_path, body: reply)
      persist(path: "#{path}/members", body: members)
    end

    after { @db.disconnect }

    def persist(path:, body:, reader: reader_key)
      storage.record_response(request_url: "https://graph.microsoft.com/v1.0#{path}", method: 'GET',
                              reader_key: reader, tenant_id: 'tenant', body: body, status: 200,
                              representation_key: Legion::JSON.dump({ accept: 'application/json', prefer: nil }))
    end

    def absorb
      absorber.absorb(url: url, context: { token: token })
    end

    it 'preserves complete message, reply, card and member evidence with canonical versioned lineage' do
      expect(absorb).to include(success: true, chunks: 2)
      thread = published.find { |item| item[:content_type] == thread_type }
      participants = published.find { |item| item[:content_type] == member_type }
      expect(Legion::JSON.load(thread[:content])).to eq(Legion::JSON.load(Legion::JSON.dump([message, reply])))
      expect(Legion::JSON.load(participants[:content])).to eq(Legion::JSON.load(Legion::JSON.dump([members])))
      expect(thread).to include(scope: :local, access_scope: 'private', metadata: include(reader_key: reader_key, principal_id: 17))
      [message_path, reply_path].each do |source_path|
        evidence = storage.source_message(reader_key: reader_key, source_path: source_path)
        expect(thread[:tags]).to include("reader:#{reader_key}", "source_path:#{evidence[:source_path]}",
                                         "source_version:#{evidence[:source_path]}=#{evidence[:version]}")
      end
    end

    it 'rejects unpersisted root content instead of substituting fetched bytes' do
      message['body']['content'] = 'unpersisted replacement'
      expect(absorb).to include(success: false, partial: true)
      expect(published.map { |item| item[:content_type] }).not_to include(thread_type)
      expect(storage.source_message(reader_key: reader_key, source_path: message_path).dig(:message, :body)).to include('Keep')
    end

    it 'requires proof for every contributing reply and member collection' do
      reply['body']['content'] = 'unpersisted reply'
      members['value'].first['userId'] = 'unpersisted-person'
      expect(absorb).to include(success: false, chunks: 0)
      expect(published).to eq([])
    end

    it 'does not publish source content for another process principal' do
      allow(Legion::Identity::Process).to receive(:db_principal_id).and_return(99)
      expect(absorb).to include(success: false, chunks: 0)
      expect(published).to eq([])
      expect(storage.source_message(reader_key: reader_key, source_path: message_path)).to include(success: true)
    end

    it 'does not borrow observations from another reader' do
      storage.record_reader(token_hash: Digest::SHA256.hexdigest(token), reader_key: 'other-reader',
                            tenant_id: 'tenant', subject_id: 'owner', subject_kind: 'user', expires_at: Time.now + 300)
      expect(absorb).to include(success: false, chunks: 0)
      expect(published).to eq([])
    end

    it 'rejects a revoked reader' do
      storage.invalidate_reader(reader_key: reader_key)
      expect(absorb).to include(success: false, chunks: 0)
      expect(published).to eq([])
    end

    it 'checks authorization again after source collection revokes the reader' do
      method = channel ? :list_channel_message_replies : :list_message_replies
      allow(message_runner).to receive(method) do
        storage.invalidate_reader(reader_key: reader_key)
        { result: { 'value' => [reply] } }
      end
      expect(absorb).to include(success: false, chunks: 0)
      expect(published).to eq([])
    end

    it 'rechecks process ownership after claiming and does not replay the rejected claim' do
      allow(storage).to receive(:claim_projection).and_wrap_original do |original, **args|
        result = original.call(**args)
        allow(Legion::Identity::Process).to receive(:db_principal_id).and_return(99)
        result
      end
      expect(absorb).to include(success: false, chunks: 0)
      expect(published).to eq([])

      allow(storage).to receive(:claim_projection).and_call_original
      allow(Legion::Identity::Process).to receive(:db_principal_id).and_return(17)
      expect(absorb).to include(success: false, chunks: 1)
      expect(published.map { |item| item[:content_type] }).to eq([member_type])
    end

    it 'rejects a source version changed after the projection claim' do
      allow(storage).to receive(:claim_projection).and_wrap_original do |original, **args|
        result = original.call(**args)
        changed = message.merge('lastModifiedDateTime' => '2026-10-02T12:00:00Z', 'body' => { 'content' => 'edited after claim' })
        persist(path: message_path, body: changed)
        result
      end
      expect(absorb).to include(success: false, partial: true)
      expect(published).to eq([])
      expect(storage.source_message(reader_key: reader_key, source_path: message_path).dig(:message, :body)).to eq('edited after claim')
    end

    it 'rejects member evidence replaced by a new collection generation after claiming' do
      allow(storage).to receive(:claim_projection).and_wrap_original do |original, **args|
        result = original.call(**args)
        persist(path: "#{path}/members", body: { 'value' => [] }) if args[:projection].end_with?(member_type)
        result
      end
      expect(absorb).to include(success: false, chunks: 1)
      expect(published.map { |item| item[:content_type] }).to eq([thread_type])
    end

    it 'rejects revoked membership proof without discarding authorized message evidence' do
      storage.invalidate_reader(reader_key: reader_key, resource_path: "#{path}/members")
      expect(absorb).to include(success: false)
      expect(published.map { |item| item[:content_type] }).not_to include(member_type)
    end

    it 'rejects stale fetched bytes after a persisted edit or deletion' do
      changed = message.merge('lastModifiedDateTime' => '2026-10-02T12:00:00Z', 'body' => { 'content' => 'edited' })
      persist(path: message_path, body: changed)
      absorb
      expect(published.map { |item| item[:content_type] }).not_to include(thread_type)
      persist(path: message_path, body: changed.merge('deletedDateTime' => '2026-10-03T12:00:00Z'))
      published.clear
      absorb
      expect(published.map { |item| item[:content_type] }).not_to include(thread_type)
    end

    it 'publishes a new persisted version once and never repeats a completed projection' do
      absorb
      message['body']['content'] = 'new durable version'
      message['lastModifiedDateTime'] = '2026-10-02T12:00:00Z'
      persist(path: message_path, body: message)
      absorb
      absorb
      expect(published.count { |item| item[:content_type] == thread_type }).to eq(2)
    end

    it 'does not replay an unknown external outcome and still collects members' do
      attempts = 0
      allow(absorber).to receive(:absorb_to_knowledge) do
        attempts += 1
        raise IOError, 'Apollo response lost'
      end
      expect(absorb).to include(success: false, partial: true)
      expect(absorb).to include(success: false)
      expect(attempts).to eq(1)
      expect(published.map { |item| item[:content_type] }).to include(member_type)
      expect(storage.source_message(reader_key: reader_key, source_path: message_path)).to include(success: true)
    end

    it 'reports unavailable projection backends without discarding persisted sources' do
      allow(absorber).to receive(:absorb_to_knowledge).and_return(success: false, error: :apollo_not_available)
      allow(absorber).to receive(:absorb_raw).and_return(success: false, error: :apollo_not_available)
      expect(absorb).to include(success: false, partial: true, chunks: 0)
      expect(absorb).to include(success: false, partial: true, chunks: 0)
      expect(storage.source_message(reader_key: reader_key, source_path: reply_path)).to include(success: true)
      expect(absorber).to have_received(:absorb_to_knowledge).once
      expect(absorber).to have_received(:absorb_raw).once
    end
  end
end
