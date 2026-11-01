# frozen_string_literal: true

require 'spec_helper'
require 'sequel'
require 'sqlite3'
require 'legion/data'

RSpec.describe Legion::Extensions::MicrosoftTeams::Runners::MeetingArtifacts do
  let(:runner) { Object.new.extend(described_class) }

  describe '#ingest_meetings' do
    let(:storage) { Legion::Extensions::MicrosoftTeams::Runners::Storage }
    let(:absorber) { Legion::Extensions::MicrosoftTeams::Absorbers::Meeting.new }
    let(:token) do
      claims = { tid: 'tenant', oid: 'owner', scp: 'OnlineMeetings.Read', exp: Time.now.to_i + 600 }
      "header.#{Base64.urlsafe_encode64(Legion::JSON.dump(claims), padding: false)}.signature"
    end
    let(:meeting) { { 'id' => 'm1', 'subject' => 'Planning', 'joinWebUrl' => 'https://teams.microsoft.com/meet/m1' } }
    let(:transcript) { "WEBVTT\n\n00:00:00.000 --> 00:00:05.000\n#{'Complete transcript. ' * 1000}" }
    let(:insight) { { 'id' => 'i1', 'meetingNotes' => [{ 'text' => 'Full insight without action items' }] } }
    let(:next_link) { 'https://graph.microsoft.com/v1.0/me/onlineMeetings?$skiptoken=opaque%2Btoken%3D' }
    let(:requests) { [] }
    let(:published) { [] }
    let(:statuses) { {} }
    let(:max_pages) { 2 }
    let(:persistence_enabled) { true }
    let(:responses) do
      {
        '/v1.0/me/onlineMeetings'                           => { 'value' => [meeting] },
        '/v1.0/me/onlineMeetings/m1'                        => meeting,
        '/v1.0/me/onlineMeetings/m1/transcripts'            => { 'value' => [{ 'id' => 't1' }] },
        '/v1.0/me/onlineMeetings/m1/transcripts/t1/content' => transcript,
        '/v1.0/me/onlineMeetings/m1/aiInsights'             => { 'value' => [insight] }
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
      allow(runner).to receive(:settings).and_return(store: { max_pages: max_pages })
      connection = Faraday.new(url: 'https://graph.microsoft.com/v1.0') do |conn|
        conn.use Legion::Extensions::MicrosoftTeams::Faraday::ReadStore,
                 configuration: { enabled: persistence_enabled, authorization_ttl: 300 }, refresh: true
        conn.response :json, content_type: /\bjson$/
        conn.headers['Authorization'] = "Bearer #{token}"
        conn.adapter :test do |stub|
          stub.get(%r{\A/v1\.0/}) do |env|
            requests << env.url.to_s
            query = env.params.except('$top')
            route = responses.keys.find do |key|
              uri = URI.parse(key)
              uri.path == env.url.path && URI.decode_www_form(uri.query.to_s).to_h == query
            end
            payload = responses.fetch(route)
            content = payload.is_a?(String)
            [statuses.fetch(route, 200),
             { 'Content-Type' => content ? 'text/vtt' : 'application/json' },
             content ? payload : Legion::JSON.dump(payload)]
          end
        end
      end
      allow(runner).to receive(:graph_connection).and_return(connection)
      meetings = Object.new.extend(Legion::Extensions::MicrosoftTeams::Runners::Meetings)
      transcripts = Object.new.extend(Legion::Extensions::MicrosoftTeams::Runners::Transcripts)
      insights = Object.new.extend(Legion::Extensions::MicrosoftTeams::Runners::AiInsights)
      [meetings, transcripts, insights].each { |source| allow(source).to receive(:graph_connection).and_return(connection) }
      allow(absorber).to receive(:meetings_runner).and_return(meetings)
      allow(absorber).to receive(:transcripts_runner).and_return(transcripts)
      allow(absorber).to receive(:ai_insights_runner).and_return(insights)
      allow(Legion::Extensions::MicrosoftTeams::Absorbers::Meeting).to receive(:new).and_return(absorber)
      allow(absorber).to receive(:absorb_to_knowledge) do |**payload|
        published << payload
        { success: true }
      end
    end

    after { @db.disconnect }

    def stored_meeting_resources(kind:)
      reader = storage.reader_context(token_hash: Digest::SHA256.hexdigest(token))
      storage.read_resources(reader_key: reader.fetch(:reader_key), kind: kind).fetch(:resources)
    end

    it 'collects opaque pages durably before native-ID resolution and complete artifact publication' do
      responses['/v1.0/me/onlineMeetings']['@odata.nextLink'] = next_link
      responses[URI.parse(next_link).request_uri] = { 'value' => [] }
      allow(absorber).to receive(:absorb_to_knowledge) do |**payload|
        expect(stored_meeting_resources(kind: 'meeting')).to include(include(body: meeting))
        cursor_request = requests.index { |url| URI.decode_www_form(URI.parse(url).query.to_s).include?(['$skiptoken', 'opaque+token=']) }
        expect(cursor_request).to be < requests.index('https://graph.microsoft.com/v1.0/me/onlineMeetings/m1')
        published << payload
        { success: true }
      end

      expect(runner.ingest_meetings(token: token)).to include(success: true, partial: false, pages: 2, meetings: 1, processed: 1, chunks: 2)
      expect(published).to include(include(content: transcript, access_scope: 'private'))
      expect(stored_meeting_resources(kind: 'meeting_insight')).to include(include(body: insight))
      expect(runner.ingest_meetings(token: token)).to include(success: true, chunks: 0, skipped: 2)
      expect(published.size).to eq(2)
    end

    it 'reports the page bound as incomplete without dropping already durable meetings' do
      responses['/v1.0/me/onlineMeetings']['@odata.nextLink'] = next_link
      allow(runner).to receive(:settings).and_return(store: { max_pages: 1 })

      expect(runner.ingest_meetings(token: token)).to include(success: false, partial: true, pages: 1, processed: 1,
                                                              next_link: next_link, errors: include('meeting_collection_incomplete'))
      expect(requests).not_to include(next_link)
      expect(stored_meeting_resources(kind: 'transcript')).to include(include(body: transcript))
    end

    it 'does not forward the delegated credential to a foreign pagination origin' do
      responses['/v1.0/me/onlineMeetings']['@odata.nextLink'] = 'https://attacker.example/steal'
      expect(runner.ingest_meetings(token: token)).to include(success: false, processed: 1, errors: include('meeting_page_origin_rejected'))
      expect(requests).to all(start_with('https://graph.microsoft.com/'))
    end

    it 'rejects cycles without fetching or projecting a page twice' do
      responses['/v1.0/me/onlineMeetings']['@odata.nextLink'] = 'https://graph.microsoft.com/v1.0/me/onlineMeetings'
      expect(runner.ingest_meetings(token: token)).to include(success: false, pages: 1, processed: 1, errors: include('meeting_page_cycle'))
      expect(requests.count('https://graph.microsoft.com/v1.0/me/onlineMeetings')).to eq(1)
    end

    it 'reports a later HTTP error without erasing successful earlier collection' do
      responses['/v1.0/me/onlineMeetings']['@odata.nextLink'] = next_link
      responses[URI.parse(next_link).request_uri] = { 'error' => { 'code' => 'ServiceUnavailable' } }
      statuses[URI.parse(next_link).request_uri] = 503
      expect(runner.ingest_meetings(token: token)).to include(success: false, partial: true, pages: 1, processed: 1,
                                                              errors: include('meeting_page_failed'))
    end

    it 'continues subsequent meetings after native-ID lookup fails without trusting the list body' do
      responses['/v1.0/me/onlineMeetings']['value'] = [meeting.merge('id' => 'missing'), meeting]
      responses['/v1.0/me/onlineMeetings/missing'] = { 'error' => { 'code' => 'NotFound' } }
      statuses['/v1.0/me/onlineMeetings/missing'] = 404
      expect(runner.ingest_meetings(token: token)).to include(success: false, partial: true, meetings: 2, processed: 1, failed: 1, chunks: 2)
      expect(published.map { |item| item[:content] }).to include(transcript)
    end

    it 'retains raw artifacts when an optional backend rejects publication and never retries its terminal claims' do
      attempts = 0
      allow(absorber).to receive(:absorb_to_knowledge) do
        attempts += 1
        { success: false }
      end
      2.times do
        expect(runner.ingest_meetings(token: token)).to include(success: false, partial: true, failed: 1, chunks: 0)
      end
      expect(attempts).to eq(2)
      expect(stored_meeting_resources(kind: 'transcript')).to include(include(body: transcript))
      expect(stored_meeting_resources(kind: 'meeting_insight')).to include(include(body: insight))
    end

    it 'does not project durable sources into a different process owner' do
      allow(Legion::Identity::Process).to receive(:db_principal_id).and_return(99)
      expect(runner.ingest_meetings(token: token)).to include(success: false, failed: 1, chunks: 0)
      expect(published).to eq([])
      expect(stored_meeting_resources(kind: 'transcript')).to include(include(body: transcript))
    end

    context 'when persistence is disabled' do
      let(:persistence_enabled) { false }

      it 'does not derive from an unpersisted meeting collection or claim success' do
        expect(runner.ingest_meetings(token: token)).to include(success: false, meetings: 0, processed: 0,
                                                                errors: include('meeting_page_not_persisted'))
        expect(published).to eq([])
        expect(requests).to eq(['https://graph.microsoft.com/v1.0/me/onlineMeetings'])
      end
    end
  end
end
