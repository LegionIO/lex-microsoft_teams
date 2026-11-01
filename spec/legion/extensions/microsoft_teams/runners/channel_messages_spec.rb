# frozen_string_literal: true

require 'spec_helper'
require 'sequel'
require 'sqlite3'
require 'legion/data'
require 'legion/extensions/microsoft_teams/actors/channel_poller'

RSpec.describe Legion::Extensions::MicrosoftTeams::Runners::ChannelMessages do
  let(:runner) { Object.new.extend(described_class) }

  describe 'Graph message routes' do
    let(:team_id) { 'team/1+%' }
    let(:channel_id) { '19:channel@thread.tacv2' }
    let(:collection_path) { '/v1.0/teams/team%2F1%2B%25/channels/19%3Achannel%40thread.tacv2/messages' }
    let(:headers) { { 'Content-Type' => 'application/json' } }

    it 'preserves encoded native ids, HTML and attachments across channel writes, reads, edits and replies' do
      stored = {}
      replies = []
      connection = Faraday.new(url: 'https://graph.microsoft.com/v1.0') do |conn|
        conn.request :json
        conn.response :json
        conn.adapter :test do |stub|
          stub.post(collection_path) do |env|
            stored = Legion::JSON.load(env.body).merge(id: 'message/1')
            [201, headers, Legion::JSON.dump(stored)]
          end
          stub.get("#{collection_path}/message%2F1") { [200, headers, Legion::JSON.dump(stored)] }
          stub.patch("#{collection_path}/message%2F1") do |env|
            stored.merge!(Legion::JSON.load(env.body))
            [200, headers, Legion::JSON.dump(stored)]
          end
          stub.post("#{collection_path}/message%2F1/replies") do |env|
            replies << Legion::JSON.load(env.body).merge(id: 'reply-1', replyToId: 'message/1')
            [201, headers, Legion::JSON.dump(replies.last)]
          end
          stub.get("#{collection_path}/message%2F1/replies") { [200, headers, Legion::JSON.dump({ value: replies })] }
        end
      end
      allow(runner).to receive(:graph_connection).and_return(connection)
      runner.send_channel_message(team_id: team_id, channel_id: channel_id, content: '<b>Original</b>',
                                  content_type: 'html', attachments: [{ id: 'card-1', content: '{"detail":"all"}' }])
      fetched = runner.get_channel_message(team_id: team_id, channel_id: channel_id, message_id: 'message/1')
      expect(fetched[:result]).to include('id' => 'message/1', 'body' => { 'contentType' => 'html', 'content' => '<b>Original</b>' },
                                          'attachments' => [{ 'id' => 'card-1', 'content' => '{"detail":"all"}' }])
      runner.edit_channel_message(team_id: team_id, channel_id: channel_id, message_id: 'message/1', content: 'Revised')
      expect(runner.get_channel_message(team_id: team_id, channel_id: channel_id, message_id: 'message/1')[:result])
        .to include('body' => { 'contentType' => 'text', 'content' => 'Revised' }, 'attachments' => fetched[:result]['attachments'])
      runner.reply_to_channel_message(team_id: team_id, channel_id: channel_id, message_id: 'message/1', content: 'Thread detail')
      expect(runner.list_channel_message_replies(team_id: team_id, channel_id: channel_id, message_id: 'message/1')[:result])
        .to eq('value' => [{ 'id' => 'reply-1', 'replyToId' => 'message/1',
                            'body' => { 'contentType' => 'text', 'content' => 'Thread detail' } }])
    end

    it 'follows opaque pagination URLs without rebuilding their cursor and retains the bounded continuation' do
      next_link = 'https://graph.microsoft.com/v1.0/opaque-page?%24skiptoken=a%2Fb%2Bc%3D'
      remaining = 'https://graph.microsoft.com/v1.0/opaque-page?%24skiptoken=unfetched%2Bcursor'
      connection = Faraday.new(url: 'https://graph.microsoft.com/v1.0') do |conn|
        conn.response :json
        conn.adapter :test do |stub|
          stub.get(collection_path) do
            [200, headers, Legion::JSON.dump({ '@odata.context' => 'messages', 'value' => [{ 'id' => 'root-1' }],
                                              '@odata.nextLink' => next_link })]
          end
          stub.get("#{collection_path}/message%2F1/replies") do
            [200, headers, Legion::JSON.dump({ 'value' => [{ 'id' => 'reply-1' }], '@odata.nextLink' => next_link })]
          end
          stub.get('/v1.0/opaque-page') do |env|
            expect(env.url.to_s).to eq(next_link)
            [200, headers, Legion::JSON.dump({ 'value' => [{ 'id' => 'second-page' }], '@odata.nextLink' => remaining })]
          end
        end
      end
      allow(runner).to receive(:graph_connection).and_return(connection)
      expect(runner.list_channel_messages(team_id: team_id, channel_id: channel_id, max_pages: 2)[:result])
        .to include('value' => [{ 'id' => 'root-1' }, { 'id' => 'second-page' }], '@odata.nextLink' => remaining)
      expect(runner.list_channel_message_replies(team_id: team_id, channel_id: channel_id, message_id: 'message/1', max_pages: 2)[:result])
        .to include('value' => [{ 'id' => 'reply-1' }, { 'id' => 'second-page' }], '@odata.nextLink' => remaining)
    end
  end

  describe '#project_channel_messages' do
    let(:storage) { Legion::Extensions::MicrosoftTeams::Runners::Storage }
    let(:reader_key) { 'tenant:owner:delegated:channelmessage.read.all' }
    let(:token) { 'channel-reader-token' }
    let(:team_id) { 'team/1' }
    let(:channel_id) { '19:channel@thread.tacv2' }
    let(:channel_path) { '/teams/team%2F1/channels/19%3Achannel%40thread.tacv2' }
    let(:message_path) { "#{channel_path}/messages/message%2F1" }
    let(:traces) { [] }
    let(:memory_behavior) { ->(_trace) { { success: true, trace_id: 'accepted-trace' } } }
    let(:message) do
      { 'id' => 'message/1', 'createdDateTime' => '2026-10-30T12:00:00Z',
        'lastModifiedDateTime' => '2026-10-30T12:00:00Z',
        'body' => { 'contentType' => 'html', 'content' => '<p>The full <b>channel plan</b></p>' },
        'channelIdentity' => { 'teamId' => team_id, 'channelId' => channel_id },
        'from' => { 'user' => { 'id' => 'owner', 'displayName' => 'Jane' } },
        'attachments' => [{ 'id' => 'card', 'content' => '{"complete":"original adaptive card"}' }] }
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
        .and_return(identity_id: 7, principal_id: 17)
      stub_const('Legion::Identity::Process', double('process_identity', db_principal_id: 17))
      storage.record_reader(token_hash: Digest::SHA256.hexdigest(token), reader_key: reader_key, tenant_id: 'tenant',
                            subject_id: 'owner', subject_kind: 'user', expires_at: Time.now + 300)
      captured = traces
      behavior = memory_behavior
      stub_const('Legion::Extensions::Agentic::Memory::Trace::Runners::Traces', Module.new do
        define_method(:store_trace) do |**trace|
          captured << trace
          behavior.call(trace)
        end
      end)
      persist_channel_message(body: message)
    end

    after { @db.disconnect }

    def persist_channel_message(body:, path: message_path)
      storage.record_response(request_url: path, method: :get, reader_key: reader_key,
                              tenant_id: 'tenant', status: 200, body: body)
    end

    def project_channel(**)
      runner.project_channel_messages(token: token, team_id: team_id, channel_id: channel_id, messages: [message], **)
    end

    def persisted_channel_message
      storage.source_message(reader_key: reader_key, source_path: message_path)
    end

    it 'projects only durable source text with canonical versioned lineage and preserves complete raw content' do
      expect(project_channel(team_name: 'Injected text', channel_name: 'Forged title'))
        .to include(success: true, partial: false, stored: 1, failed: 0, unknown: 0)
      source = persisted_channel_message
      expect(source).to include(success: true, message: include(raw: message))
      expect(traces).to contain_exactly(
        include(content_payload: "Jane in #{team_id}/##{channel_id}: The full channel plan",
                domain_tags:     include("reader:#{reader_key}", "source_path:#{message_path}",
                                         "source_version:#{message_path}=#{source[:version]}"))
      )
      expect(@db[:teams_projection_claims].select_map(:status)).to eq(['completed'])
      expect(project_channel).to include(stored: 0, skipped: 1)
      expect(traces.length).to eq(1)
    end

    it 'rejects forged caller payloads even when their id and visible body match a durable message' do
      forged = message.merge('attachments' => [{ 'id' => 'invented-card' }])
      expect(project_channel(messages: [forged])).to include(success: false, failed: 1, stored: 0)
      expect(traces).to eq([])
      expect(@db[:teams_projection_claims].count).to eq(0)
      expect(persisted_channel_message).to include(message: include(raw: message))
    end

    it 'rejects a source from another team or channel instead of borrowing a matching native message id' do
      expect(project_channel(team_id: 'another-team')).to include(success: false, stored: 0, failed: 1)
      expect(project_channel(channel_id: 'another-channel')).to include(success: false, stored: 0, failed: 1)
      expect(traces).to eq([])
      expect(persisted_channel_message).to include(message: include(raw: message))
    end

    it 'does not project another account into the current process principal' do
      allow(Legion::Identity::Process).to receive(:db_principal_id).and_return(99)
      expect(project_channel).to include(success: false, failed: 1, stored: 0)
      expect(traces).to eq([])
      expect(persisted_channel_message).to include(message: include(raw: message))
    end

    it 'requires the current token reader to have its own source observation' do
      storage.record_reader(token_hash: Digest::SHA256.hexdigest('another-token'), reader_key: 'another-reader',
                            tenant_id: 'tenant', subject_id: 'owner', subject_kind: 'user', expires_at: Time.now + 300)
      expect(project_channel(token: 'another-token')).to include(success: false, stored: 0, failed: 1)
      expect(project_channel(token: 'unknown-token')).to include(success: false, stored: 0, failed: 1)
      expect(traces).to eq([])
      expect(persisted_channel_message).to include(message: include(raw: message))
    end

    it 'rechecks process ownership after claiming and before publishing' do
      allow(storage).to receive(:claim_projection).and_wrap_original do |original, **arguments|
        result = original.call(**arguments)
        allow(Legion::Identity::Process).to receive(:db_principal_id).and_return(99)
        result
      end
      expect(project_channel).to include(success: false, stored: 0, failed: 1)
      expect(traces).to eq([])
      expect(@db[:teams_projection_claims].select_map(:status)).to eq(['failed'])
      expect(persisted_channel_message).to include(message: include(raw: message))
    end

    it 'rechecks the exact token context after claiming rather than relying on another live token' do
      storage.record_reader(token_hash: Digest::SHA256.hexdigest('second-token'), reader_key: reader_key,
                            tenant_id: 'tenant', subject_id: 'owner', subject_kind: 'user', expires_at: Time.now + 300)
      allow(storage).to receive(:claim_projection).and_wrap_original do |original, **arguments|
        result = original.call(**arguments)
        @db[:teams_reader_contexts].where(token_hash: Digest::SHA256.hexdigest(token)).update(expires_at: Time.now - 1)
        result
      end
      expect(project_channel).to include(success: false, stored: 0, failed: 1)
      expect(traces).to eq([])
      expect(@db[:teams_projection_claims].select_map(:status)).to eq(['failed'])
    end

    it 'rejects a source grant revoked after the durable claim without deleting the captured raw source' do
      allow(storage).to receive(:claim_projection).and_wrap_original do |original, **arguments|
        result = original.call(**arguments)
        storage.invalidate_reader(reader_key: reader_key, resource_path: message_path)
        result
      end
      expect(project_channel).to include(success: false, stored: 0, failed: 1)
      expect(traces).to eq([])
      expect(@db[:teams_projection_claims].select_map(:status)).to eq(['failed'])
      expect(Legion::JSON.load(@db[:teams_source_messages].first[:raw_json]))
        .to eq(Legion::JSON.load(Legion::JSON.dump(message)))
    end

    it 'rejects a revision replaced after claiming and allows only the newer source version to publish' do
      revised = message.merge('body'                 => { 'content' => 'The revised channel plan' },
                              'lastModifiedDateTime' => '2026-10-31T13:00:00Z')
      allow(storage).to receive(:claim_projection).and_wrap_original do |original, **arguments|
        result = original.call(**arguments)
        persist_channel_message(body: revised)
        result
      end
      expect(project_channel).to include(success: false, stored: 0, failed: 1)
      expect(traces).to eq([])
      expect(persisted_channel_message).to include(message: include(raw: revised))
      expect(@db[:teams_projection_claims].select_map(:status)).to eq(['failed'])
      expect(project_channel(messages: [revised])).to include(success: true, stored: 1)
      expect(traces).to contain_exactly(include(content_payload: include('The revised channel plan')))
      expect(@db[:teams_projection_claims].select_map(:status)).to contain_exactly('failed', 'completed')
    end

    it 'reports unavailable Memory without touching durable source data or claiming a projection' do
      hide_const('Legion::Extensions::Agentic::Memory::Trace::Runners::Traces')
      expect(project_channel).to include(success: false, partial: true, error: :memory_unavailable, stored: 0, skipped: 1)
      expect(persisted_channel_message).to include(message: include(raw: message))
      expect(@db[:teams_projection_claims].count).to eq(0)
    end

    context 'when Memory returns rejected, unacknowledged and accepted results in one batch' do
      let(:outcomes) do
        [{ success: false, trace_id: 'rejected' }, { success: true, trace_id: ' ' },
         { success: true }, { 'trace_id' => 'accepted' }]
      end
      let(:memory_behavior) { ->(_trace) { outcomes.shift } }

      it 'counts only acknowledgments and never replays completed, failed or unknown claims' do
        messages = (1..4).map { |index| message.merge('id' => "batch-#{index}") }
        persist_channel_message(path: "#{channel_path}/messages", body: { 'value' => messages })
        expect(project_channel(messages: messages)).to include(success: false, partial: true, stored: 1, failed: 1, unknown: 2)
        expect(@db[:teams_projection_claims].order(:source_key).select_map(:status)).to eq(%w[failed unknown unknown completed])
        expect(project_channel(messages: messages)).to include(success: false, stored: 0, skipped: 1, failed: 1, unknown: 2)
        expect(traces.length).to eq(4)
        messages.each do |item|
          source = storage.source_message(reader_key: reader_key, source_path: "#{channel_path}/messages/#{item['id']}")
          expect(source).to include(success: true, message: include(raw: item))
        end
      end
    end

    context 'when an optional Memory write raises after an uncertain external effect' do
      let(:memory_behavior) do
        lambda do |trace|
          raise IOError, 'acknowledgment lost' if trace[:content_payload].include?('The full channel plan')

          { trace_id: 'second-accepted' }
        end
      end

      it 'finalizes uncertainty and continues processing independent messages without replay' do
        second = message.merge('id' => 'second', 'body' => { 'content' => 'An independent message' })
        persist_channel_message(path: "#{channel_path}/messages/second", body: second)
        expect(project_channel(messages: [message, second])).to include(success: false, partial: true, stored: 1, unknown: 1)
        expect(@db[:teams_projection_claims].select_map(:status)).to contain_exactly('unknown', 'completed')
        expect(project_channel(messages: [message, second])).to include(stored: 0, skipped: 1, unknown: 1)
        expect(traces.map { |trace| trace[:content_payload] }).to contain_exactly(
          "Jane in #{team_id}/##{channel_id}: The full channel plan", "Jane in #{team_id}/##{channel_id}: An independent message"
        )
        expect(persisted_channel_message).to include(message: include(raw: message))
      end
    end

    context 'when polled by the actor' do
      let(:actor) { Legion::Extensions::MicrosoftTeams::Actor::ChannelPoller.allocate }
      let(:poll_settings) { { channel_poller: { store_traces: false, all_channels: false } } }
      let(:polled_message) { message.merge('id' => 'polled') }
      let(:token) do
        claims = { tid: 'tenant', oid: 'owner', scp: 'ChannelMessage.Read.All', exp: Time.now.to_i + 600 }
        "header.#{Base64.urlsafe_encode64(Legion::JSON.dump(claims), padding: false)}.signature"
      end
      let(:poll_connection) do
        Faraday.new(url: 'https://graph.microsoft.com/v1.0') do |conn|
          conn.use Legion::Extensions::MicrosoftTeams::Faraday::ReadStore,
                   configuration: { enabled: true, authorization_ttl: 300 }, refresh: true
          conn.response :json
          conn.headers['Authorization'] = "Bearer #{token}"
          conn.adapter :test do |stub|
            stub.get("/v1.0#{channel_path}/messages") do
              [200, { 'Content-Type' => 'application/json' }, Legion::JSON.dump({ 'value' => [polled_message] })]
            end
          end
        end
      end

      before { allow(actor).to receive_messages(settings: poll_settings, graph_connection: poll_connection) }

      def poll_channel
        actor.send(:poll_channel, token: token, team_id: team_id, team_name: 'Team',
                                  channel: { 'id' => channel_id, 'displayName' => 'General' })
      end

      it 'captures raw Graph messages with optional traces off, then projects each durable version at most once when enabled' do
        poll_channel
        current_reader = storage.reader_context(token_hash: Digest::SHA256.hexdigest(token)).fetch(:reader_key)
        source = storage.source_message(reader_key: current_reader, source_path: "#{channel_path}/messages/polled")
        expect(source).to include(success: true, message: include(raw: polled_message))
        expect(traces).to eq([])
        expect(@db[:teams_projection_claims].count).to eq(0)

        poll_settings[:channel_poller][:store_traces] = true
        2.times { poll_channel }
        expect(traces).to contain_exactly(include(content_payload: include('The full channel plan')))
        expect(@db[:teams_projection_claims].select_map(:status)).to eq(['completed'])
      end

      it 'uses the declared all_channels flag to select General or all available channels' do
        general = { 'id' => 'general', 'displayName' => 'General' }
        project = { 'id' => 'project', 'displayName' => 'Project' }
        expect(actor.send(:select_channels, [general, project])).to eq([general])
        poll_settings[:channel_poller][:all_channels] = true
        expect(actor.send(:select_channels, [general, project])).to eq([general, project])
      end
    end
  end
end
