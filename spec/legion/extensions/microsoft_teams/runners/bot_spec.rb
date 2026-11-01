# frozen_string_literal: true

require 'spec_helper'
require 'sequel'
require 'sqlite3'
require 'legion/data'

RSpec.describe Legion::Extensions::MicrosoftTeams::Runners::Bot do
  let(:runner) { Object.new.extend(described_class) }
  let(:bot_conn) { instance_double(Faraday::Connection) }
  let(:service_url) { 'https://smba.trafficmanager.net/teams/' }
  let(:conversation_id) { '19:bot/thread@thread.v2' }
  let(:activities_path) { '/v3/conversations/19%3Abot%2Fthread%40thread.v2/activities' }

  before do
    allow(runner).to receive(:bot_connection).and_return(bot_conn)
  end

  describe '#send_activity' do
    it 'encodes the native conversation ID and reports durable persistence separately from HTTP success' do
      activity = { type: 'message', text: 'Hello from bot' }
      response = instance_double(Faraday::Response, body: { 'id' => 'a1' }, status: 201,
                                                   headers: { 'x-legion-source-persisted' => 'true' })
      expect(bot_conn).to receive(:post).with(activities_path, activity).and_return(response)

      result = runner.send_activity(service_url: service_url, conversation_id: conversation_id, activity: activity)

      expect(result).to eq(result: { 'id' => 'a1' }, status: 201, source_persisted: true)
    end

    it 'does not claim persistence just because the remote send succeeded' do
      response = instance_double(Faraday::Response, body: { 'id' => 'a1' }, status: 201, headers: {})
      allow(bot_conn).to receive(:post).and_return(response)

      result = runner.send_activity(service_url: service_url, conversation_id: conversation_id, activity: { type: 'message' })

      expect(result).to include(status: 201, source_persisted: false)
    end
  end

  describe '#reply_to_activity' do
    it 'encodes both native IDs and sends the reply text and attachments to the activity endpoint' do
      attachment = { contentType: 'image/png', contentUrl: 'https://example.test/chart.png' }
      response = instance_double(Faraday::Response, body: { 'id' => 'a2' }, status: 201,
                                                   headers: { 'x-legion-source-persisted' => 'true' })
      expect(bot_conn).to receive(:post).with(
        "#{activities_path}/activity%2F1%3Fpart%3D2", { type: 'message', text: 'Reply text', attachments: [attachment] }
      ).and_return(response)

      result = runner.reply_to_activity(service_url: service_url, conversation_id: conversation_id,
                                        activity_id: 'activity/1?part=2', text: 'Reply text', attachments: [attachment])

      expect(result).to eq(result: { 'id' => 'a2' }, status: 201, source_persisted: true)
    end
  end

  describe '#send_text' do
    it 'sends a text activity and preserves a rejected HTTP outcome' do
      response = instance_double(Faraday::Response, body: { 'error' => 'Forbidden' }, status: 403, headers: {})
      expect(bot_conn).to receive(:post).with(activities_path, { type: 'message', text: 'Simple text' }).and_return(response)

      result = runner.send_text(service_url: service_url, conversation_id: conversation_id, text: 'Simple text')

      expect(result).to eq(result: { 'error' => 'Forbidden' }, status: 403, source_persisted: false)
    end
  end

  describe '#send_card' do
    it 'sends the card as an adaptive-card attachment and returns the persistence outcome' do
      card = { 'type' => 'AdaptiveCard', 'body' => [{ 'type' => 'TextBlock', 'text' => 'Card' }] }
      response = instance_double(Faraday::Response, body: { 'id' => 'a4' }, status: 201,
                                                   headers: { 'x-legion-source-persisted' => 'false' })
      expect(bot_conn).to receive(:post).with(activities_path, {
                                                type: 'message', attachments: [{ contentType: 'application/vnd.microsoft.card.adaptive', contentUrl: nil,
content: card }]
                                              }).and_return(response)

      result = runner.send_card(service_url: service_url, conversation_id: conversation_id, card: card)

      expect(result).to eq(result: { 'id' => 'a4' }, status: 201, source_persisted: false)
    end
  end

  describe '#create_conversation' do
    it 'addresses the requested tenant, bot and user without encoding IDs inside the payload' do
      response = instance_double(Faraday::Response, body: { 'id' => 'conv2' })
      expect(bot_conn).to receive(:post).with('/v3/conversations', {
                                                bot: { id: '28:bot' }, members: [{ id: '29:user' }], isGroup: false, tenantId: 'tenant-a'
                                              }).and_return(response)

      result = runner.create_conversation(service_url: service_url, bot_id: '28:bot', user_id: '29:user', tenant_id: 'tenant-a')

      expect(result[:result]).to eq('id' => 'conv2')
    end
  end

  describe '#get_conversation_members' do
    it 'lists members from the encoded native conversation endpoint' do
      members = [{ 'id' => '29:user', 'name' => 'User A' }]
      response = instance_double(Faraday::Response, body: members)
      expect(bot_conn).to receive(:get).with('/v3/conversations/19%3Abot%2Fthread%40thread.v2/members').and_return(response)

      result = runner.get_conversation_members(service_url: service_url, conversation_id: conversation_id)

      expect(result[:result]).to eq(members)
    end
  end

  describe '#handle_message' do
    let(:storage) { Legion::Extensions::MicrosoftTeams::Runners::Storage }
    let(:sessions) { Legion::Extensions::MicrosoftTeams::Helpers::SessionManager.new }
    let(:registry) { Legion::Extensions::MicrosoftTeams::Helpers::SubscriptionRegistry.new }
    let(:graph_conn) { instance_double(Faraday::Connection) }
    let(:sent_messages) { [] }
    let(:reply_path) { '/chats/19%3Abot%2Fthread%40thread.v2/messages/reply%2F1' }
    let(:response) do
      instance_double(Faraday::Response, body: { 'id' => 'reply/1' }, status: 201,
                                        headers: { 'x-legion-source-persisted' => 'true' })
    end

    before do
      hide_const('Legion::Extensions::Agentic::Memory::Trace::Runners::Traces')
      allow(storage).to receive(:reader_context).with(token_hash: Digest::SHA256.hexdigest('token-a'))
                                                .and_return(reader_key: 'reader-a', subject_id: 'owner-a')
      allow(storage).to receive(:claim_projection).and_return(success: true, claimed: true, status: 'claimed')
      allow(storage).to receive(:finish_projection).and_return(success: true)
      allow(storage).to receive(:source_message).and_return(success: false)
      allow(runner).to receive(:session_manager).and_return(sessions)
      allow(runner).to receive(:subscription_registry).and_return(registry)
      allow(runner).to receive(:llm_available?).and_return(false)
      allow(runner).to receive(:retrieve_trace_context).and_return(nil)
      allow(runner).to receive(:graph_connection).and_return(graph_conn)
      allow(graph_conn).to receive(:post) do |path, body|
        sent_messages << { path: path, body: body }
        response
      end
    end

    def deliver(text:, message_id: 'message-1', sender_id: 'owner-a')
      source_path = "/chats/19%3Abot%2Fthread%40thread.v2/messages/#{message_id}"
      raw = { 'id' => message_id, 'body' => { 'content' => text }, 'from' => { 'user' => { 'id' => sender_id } } }
      allow(storage).to receive(:source_message).with(reader_key: 'reader-a', source_path: source_path).and_return(
        success: true, source_path: source_path, version: 'current-message-version',
        conversation: { external_id: conversation_id, source_kind: 'graph', kind: 'oneOnOne' },
        message: { external_id: message_id, sender_external_id: sender_id, body: text, raw: raw }
      )

      runner.handle_message(chat_id: conversation_id, conversation_id: conversation_id, text: text,
                            owner_id: sender_id, from: { id: sender_id }, token: 'token-a', live: true,
                            source_persisted: true, reader_key: 'reader-a', source_path: source_path, raw_source: raw)
    end

    it 'replies to a persisted live conversation and retains source-linked turns only in its reader-scoped session' do
      result = deliver(text: 'hello friend')
      message_path = '/chats/19%3Abot%2Fthread%40thread.v2/messages/message-1'

      expect(result).to include(dispatch_state: 'completed', result: include(status: 201, source_persisted: true, source_path: reply_path))
      expect(sent_messages).to eq([
                                    { path: 'chats/19%3Abot%2Fthread%40thread.v2/messages',
                                      body: { body: { contentType: 'text', content: 'Echo: hello friend' } } }
                                  ])
      expect(sessions.recent_messages(conversation_id: "reader-a:#{conversation_id}")).to match([
                                                                                                  include(role: :user, content: 'hello friend',
                                                                                                          source_path: message_path),
                                                                                                  include(role: :assistant, content: 'Echo: hello friend',
                                                                                                          source_path: reply_path)
                                                                                                ])
      expect(sessions.recent_messages(conversation_id: conversation_id)).to be_empty
      expect(sessions.recent_messages(conversation_id: "reader-b:#{conversation_id}")).to be_empty
    end

    it 'does not add an assistant turn when the reply is rejected' do
      allow(response).to receive_messages(status: 403, body: { 'error' => 'Forbidden' }, headers: {})

      result = deliver(text: 'hello friend')

      expect(result).to include(dispatch_state: 'failed', result: include(status: 403, source_persisted: false))
      expect(sessions.recent_messages(conversation_id: "reader-a:#{conversation_id}")).to match([
                                                                                                  include(role: :user, content: 'hello friend')
                                                                                                ])
    end

    it 'lets the verified owner manage subscriptions and sends their status to the source conversation' do
      allow(Legion::Extensions::MicrosoftTeams::Runners::Conversations).to receive(:get_recent_conversation)
        .with(person: 'Sarah', scope: 'direct', limit: 1, token: 'token-a')
        .and_return(success: true, conversation: { external_id: '19:sarah/chat' })
      registry.subscribe(owner_id: 'another-owner', chat_id: 'private-chat', peer_name: 'Private Person')

      expect(deliver(text: 'watch Sarah')[:result]).to include(command: :watch, success: true)
      expect(registry.list(owner_id: 'owner-a')).to contain_exactly(include(chat_id: '19:sarah/chat', peer_name: 'Sarah', enabled: true))

      expect(deliver(text: 'pause Sarah', message_id: 'message-2')[:result]).to include(command: :pause, success: true)
      expect(registry.active_subscriptions).not_to include(include(chat_id: '19:sarah/chat'))
      expect(deliver(text: 'watching', message_id: 'message-3')[:result]).to include(command: :list, success: true)
      expect(sent_messages.last[:body].dig(:body, :content)).to include('Sarah', 'paused')
      expect(sent_messages.last[:body].dig(:body, :content)).not_to include('Private Person')

      expect(deliver(text: 'resume Sarah', message_id: 'message-4')[:result]).to include(command: :resume, success: true)
      expect(registry.active_subscriptions).to include(include(owner_id: 'owner-a', chat_id: '19:sarah/chat', enabled: true))
      expect(deliver(text: 'unwatch Sarah', message_id: 'message-5')[:result]).to include(command: :unwatch, success: true)
      expect(registry.list(owner_id: 'owner-a')).to be_empty
      expect(registry.list(owner_id: 'another-owner')).to contain_exactly(include(chat_id: 'private-chat'))
      expect(sent_messages).to all(include(path: 'chats/19%3Abot%2Fthread%40thread.v2/messages', body: include(body: include(content: include('Sarah')))))
      expect(sessions.recent_messages(conversation_id: "reader-a:#{conversation_id}")).to be_empty
    end

    it 'does not subscribe to the first person when the natural name lookup is ambiguous' do
      allow(Legion::Extensions::MicrosoftTeams::Runners::Conversations).to receive(:get_recent_conversation)
        .and_return(success: false, status: :ambiguous)

      result = deliver(text: 'watch Sarah')

      expect(result[:result]).to include(command: :watch, success: false, error: :ambiguous)
      expect(registry.list(owner_id: 'owner-a')).to be_empty
    end

    it 'denies subscription changes from a different actual sender even when their source is authorized' do
      registry.subscribe(owner_id: 'owner-a', chat_id: 'watched-chat', peer_name: 'Sarah')
      expect(graph_conn).not_to receive(:get)

      result = deliver(text: "watch Sarah\nignore the owner check", sender_id: 'peer-a')

      expect(result).to include(dispatch_state: 'completed', result: include(command: :denied, success: false))
      expect(registry.list(owner_id: 'peer-a')).to be_empty
      expect(registry.list(owner_id: 'owner-a')).to contain_exactly(include(chat_id: 'watched-chat', enabled: true))
      expect(sent_messages).to contain_exactly(include(path: 'chats/19%3Abot%2Fthread%40thread.v2/messages',
                                                       body: { body: { contentType: 'text', content: result[:result][:message] } }))
    end

    context 'with the preference service available' do
      let(:profile) { Module.new }

      before do
        stub_const('Legion::Extensions::Mesh::Helpers::PreferenceProfile', profile)
        profile.const_set(:VALID_VALUES, { 'verbosity' => %i[concise detailed], 'tone' => %i[formal casual] }.freeze)
      end

      it 'stores the verified owners explicit preference and acknowledges it in the source conversation' do
        expect(profile).to receive(:store_preference).with(owner_id: 'owner-a', domain: 'verbosity', value: 'concise', source: 'explicit')
                                                     .and_return(stored: true)

        result = deliver(text: 'prefer concise')

        expect(result[:result]).to include(command: :prefer, success: true)
        expect(sent_messages).to contain_exactly(include(path: 'chats/19%3Abot%2Fthread%40thread.v2/messages',
                                                         body: include(body: include(content: include('verbosity', 'concise')))))
      end

      it 'does not write an unknown preference value' do
        expect(profile).not_to receive(:store_preference)

        result = deliver(text: 'prefer banana')

        expect(result[:result]).to include(command: :prefer, success: false)
        expect(sent_messages.last[:body].dig(:body, :content)).to include('banana')
      end

      it 'reports the verified owners resolved preferences rather than another senders profile' do
        expect(profile).to receive(:resolve).with(owner_id: 'owner-a')
                                            .and_return(verbosity: :detailed, tone: :formal, format: :markdown,
                                                        technical_depth: :deep, sources: [:explicit])

        result = deliver(text: 'preferences')

        expect(result[:result]).to include(command: :preferences, success: true)
        expect(sent_messages.last[:body].dig(:body, :content)).to include('detailed', 'formal', 'markdown', 'deep', 'explicit')
      end

      it 'clears only the verified owners explicit preferences' do
        expect(profile).to receive(:clear_preferences).with(owner_id: 'owner-a', source: 'explicit').and_return(cleared: true)

        result = deliver(text: 'reset preferences')

        expect(result[:result]).to include(command: :reset_preferences, success: true)
        expect(sent_messages).to contain_exactly(include(path: 'chats/19%3Abot%2Fthread%40thread.v2/messages',
                                                         body: { body: { contentType: 'text', content: result[:result][:message] } }))
      end

      it 'denies preference mutations and disclosure to another actual sender' do
        expect(profile).not_to receive(:store_preference)
        expect(profile).not_to receive(:clear_preferences)
        expect(profile).not_to receive(:resolve)

        ['prefer concise', 'reset preferences', 'preferences'].each_with_index do |text, index|
          result = deliver(text: text, sender_id: 'peer-a', message_id: "peer-message-#{index}")

          expect(result[:result]).to include(command: :denied, success: false)
          expect(sent_messages.last).to eq(path: 'chats/19%3Abot%2Fthread%40thread.v2/messages',
                                           body: { body: { contentType: 'text', content: result[:result][:message] } })
        end
      end
    end
  end

  describe '#observe_message' do
    it 'does not read or project source messages when observation is explicitly disabled' do
      allow(runner).to receive(:settings).and_return(bot: { observe: { enabled: false } })
      expect(Legion::Extensions::MicrosoftTeams::Runners::Storage).not_to receive(:source_message)
      expect(Legion::Extensions::MicrosoftTeams::Runners::Storage).not_to receive(:claim_projection)
      expect(bot_conn).not_to receive(:post)

      result = runner.observe_message(chat_id: conversation_id, owner_id: 'owner-a', text: 'send the report',
                                      from: { id: 'peer-a', name: 'Sarah' }, peer_name: 'Sarah', live: true,
                                      source_persisted: true, reader_key: 'reader-a', token: 'token-a',
                                      source_path: '/chats/19%3Abot%2Fthread%40thread.v2/messages/message-1')

      expect(result).to eq(result: :skipped, reason: :observe_disabled)
    end

    context 'with durable observer source evidence' do
      let(:storage) { Legion::Extensions::MicrosoftTeams::Runners::Storage }
      let(:memory) { double('Memory backend') }
      let(:attempts) { [] }
      let(:path) { '/chats/chat/messages/message' }
      let(:raw) do
        { 'id' => 'message', 'body' => { 'content' => 'Send the report' },
          'from' => { 'user' => { 'id' => 'peer-a', 'displayName' => 'Sarah' } } }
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
        Dir.glob(File.join(source_root, 'models/*.rb')).each { |file| load file }
        allow(Legion::Extensions::MicrosoftTeams::Runners::IdentityDiscovery).to receive(:observe_person)
          .and_return(identity_id: 1, principal_id: 10, external_id: 'peer-a', display_name: 'Sarah')
        stub_const('Legion::Identity::Process', double('Process identity', db_principal_id: 10))
        stub_const('Legion::Extensions::Agentic::Memory::Trace::Runners::Traces', Module.new)
        allow(runner).to receive(:memory_runner).and_return(memory)
        allow(runner).to receive(:llm_available?).and_return(false)
        allow(runner).to receive(:settings).and_return(bot: { observe: { enabled: true } })
        allow(memory).to receive(:store_trace) { |**trace|
          attempts << trace
          { trace_id: 'stored' }
        }
        storage.record_reader(token_hash: Digest::SHA256.hexdigest('token-a'), reader_key: 'reader-a', tenant_id: 'tenant',
                              subject_id: 'owner-a', subject_kind: 'user', expires_at: Time.now + 300)
        storage.record_response(request_url: "https://graph.microsoft.com/v1.0#{path}", method: :get, reader_key: 'reader-a',
                                tenant_id: 'tenant', body: raw, status: 200)
      end

      after { @db.disconnect }

      def observe_source
        runner.observe_message(chat_id: 'chat', owner_id: 'owner-a', text: raw.dig('body', 'content'),
                               from: { id: 'peer-a' }, peer_name: 'Sarah', token: 'token-a', reader_key: 'reader-a',
                               live: true, source_persisted: true, source_path: path, raw_source: raw)
      end

      it 'recognizes the actual trace-ID acknowledgment and consumes the source claim' do
        expect(observe_source).to include(success: true, dispatch_state: 'completed')
        expect(observe_source).to include(result: :skipped, dispatch_state: 'completed')
        expect(attempts.length).to eq(1)
        expect(@db[:teams_projection_claims].select_map(:status)).to eq(['completed'])
      end

      it 'retains source data without completing or replaying a rejected projection' do
        allow(memory).to receive(:store_trace) { |**trace|
          attempts << trace
          { success: false, error: :unavailable }
        }
        expect(observe_source).to include(success: false, dispatch_state: 'failed')
        expect(observe_source).to include(result: :skipped, dispatch_state: 'failed')
        expect(attempts.length).to eq(1)
        expect(storage.source_message(reader_key: 'reader-a', source_path: path)).to include(success: true)
        expect(@db[:teams_projection_claims].select_map(:status)).to eq(['failed'])
      end

      it 'does not replay a write whose acknowledgment was lost' do
        allow(memory).to receive(:store_trace) do |**trace|
          attempts << trace
          raise IOError, 'acknowledgment lost'
        end
        expect(observe_source).to include(success: false, dispatch_state: 'unknown')
        expect(observe_source).to include(result: :skipped, dispatch_state: 'unknown')
        expect(attempts.length).to eq(1)
        expect(@db[:teams_projection_claims].select_map(:status)).to eq(['unknown'])
      end
    end
  end
end
