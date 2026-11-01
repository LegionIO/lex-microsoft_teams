# frozen_string_literal: true

require 'spec_helper'
require 'sequel'
require 'sqlite3'
require 'legion/data'

RSpec.describe Legion::Extensions::MicrosoftTeams::Absorbers::Meeting do
  let(:absorber) { described_class.new }
  let(:storage) { Legion::Extensions::MicrosoftTeams::Runners::Storage }
  let(:reader_key) { 'tenant:owner:delegated:meetings.read' }
  let(:token) { 'meeting-reader-token' }
  let(:url) { 'https://teams.microsoft.com/l/meetup-join/meeting-abc' }
  let(:meeting_path) { '/me/onlineMeetings/meeting-abc' }
  let(:transcript_path) { "#{meeting_path}/transcripts/tr-1/content" }
  let(:insight_path) { "#{meeting_path}/aiInsights/insight-1" }
  let(:meeting) do
    { 'id' => 'meeting-abc', 'subject' => 'Sprint Planning',
      'participants' => { 'attendees' => [{ 'identity' => { 'user' => { 'displayName' => 'Alice' } } }] } }
  end
  let(:transcript) do
    "WEBVTT\n\n00:00:01.000 --> 00:00:04.000\n<v Alice>First decision.</v>\n\n" \
      "00:00:05.000 --> 00:00:09.000\n<v Bob>Final detail & supporting evidence.</v>\n"
  end
  let(:insight) do
    { 'id' => 'insight-1', 'meetingNotes' => [{ 'title' => 'Decision', 'text' => 'Ship next week' }],
      'actionItems' => [{ 'text' => 'Send recap', 'ownerDisplayName' => 'Alice' }],
      'viewpoint' => { 'mentionEvents' => [{ 'speaker' => 'Bob' }] } }
  end
  let(:meetings_runner) { double('meetings_runner') }
  let(:transcripts_runner) { double('transcripts_runner') }
  let(:insights_runner) { double('insights_runner') }
  let(:published) { [] }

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
    storage.record_reader(token_hash: Digest::SHA256.hexdigest(token), reader_key: reader_key,
                          tenant_id: 'tenant', subject_id: 'owner', subject_kind: 'user', expires_at: Time.now + 300)

    allow(absorber).to receive(:meetings_runner).and_return(meetings_runner)
    allow(absorber).to receive(:transcripts_runner).and_return(transcripts_runner)
    allow(absorber).to receive(:ai_insights_runner).and_return(insights_runner)
    allow(meetings_runner).to receive(:get_meeting_by_join_url).and_return(result: { 'value' => [meeting] })
    allow(transcripts_runner).to receive(:list_transcripts).and_return(result: { 'value' => [{ 'id' => 'tr-1' }] })
    allow(transcripts_runner).to receive(:get_transcript_content).and_return(result: transcript)
    allow(insights_runner).to receive(:list_meeting_ai_insights).and_return(result: { 'value' => [insight] })
    allow(absorber).to receive(:absorb_to_knowledge) do |**payload|
      published << payload
      { success: true, results: [{ success: true, mode: :async }] }
    end
    allow(absorber).to receive(:absorb_raw) do |**payload|
      published << payload
      { success: true, mode: :async }
    end
    persist(path: meeting_path, body: meeting)
    persist(path: transcript_path, body: transcript)
    persist(path: insight_path, body: insight)
  end

  after { @db.disconnect }

  def persist(path:, body:, reader: reader_key)
    storage.record_response(request_url: "https://graph.microsoft.com/v1.0#{path}", method: 'GET',
                            reader_key: reader, tenant_id: 'tenant', body: body, status: 200)
  end

  def absorb
    absorber.absorb(url: url, context: { token: token })
  end

  def claim_status(path:, body:)
    storage.claim_projection(reader_key: reader_key, source_key: "#{path}:#{Digest::SHA256.hexdigest(Legion::JSON.dump(body))}",
                             projection: 'meeting_absorption')[:status]
  end

  it 'retains complete transcript and insight content with private reader-scoped source lineage' do
    expect(absorb).to include(success: true, partial: false, meeting_id: 'meeting-abc', chunks: 3)
    transcript_projection = published.find { |item| item[:content_type] == 'meeting_transcript' }
    insight_projection = published.find { |item| item[:content_type] == 'meeting_insight' }
    participants_projection = published.find { |item| item[:content_type] == 'meeting_participants' }
    expect(transcript_projection).to include(content: transcript, access_scope: 'private', scope: :local,
                                             metadata: include(reader_key: reader_key, principal_id: 17, source_path: transcript_path))
    expect(Legion::JSON.load(insight_projection[:content])).to eq(Legion::JSON.load(Legion::JSON.dump(insight)))
    expect(insight_projection).to include(access_scope: 'private', scope: :local,
                                          metadata: include(reader_key: reader_key, source_path: insight_path))
    expect(participants_projection).to include(content: include('Alice'), access_scope: 'private', scope: :local,
                                               metadata: include(source_path: meeting_path))
    expect(transcript_projection).to include(source_file: transcript_path,
                                             metadata:    include(source_version: Digest::SHA256.hexdigest(Legion::JSON.dump(transcript))))
    expect(claim_status(path: transcript_path, body: transcript)).to eq('completed')
    expect(claim_status(path: insight_path, body: insight)).to eq('completed')
    expect(claim_status(path: meeting_path, body: meeting)).to eq('completed')
    expect(absorb).to include(success: true, chunks: 0, skipped: 3)
    expect(published.size).to eq(3)
  end

  it 'absorbs native meeting IDs through the same private source and durable claim gates' do
    allow(meetings_runner).to receive(:get_meeting).and_return(result: meeting)
    context = { token: token, meeting_id: 'meeting-abc' }
    expect(absorber.absorb(context: context)).to include(success: true, partial: false, meeting_id: 'meeting-abc', chunks: 3)
    projection = published.find { |item| item[:content_type] == 'meeting_transcript' }
    expect(projection).to include(content: transcript, access_scope: 'private', scope: :local,
                                  metadata: include(reader_key: reader_key, source_path: transcript_path))
    expect(claim_status(path: transcript_path, body: transcript)).to eq('completed')
    expect(absorber.absorb(context: context)).to include(success: true, chunks: 0, skipped: 3)
    expect(published.size).to eq(3)
  end

  it 'rejects a native-ID lookup returning a different meeting rather than projecting its artifacts' do
    allow(meetings_runner).to receive(:get_meeting).and_return(result: meeting.merge('id' => 'other-meeting'))
    expect(absorber.absorb(context: { token: token, meeting_id: 'meeting-abc' })).to include(success: false, chunks: 0)
    expect(published).to eq([])
  end

  it 'rejects artifact projections after native meeting authorization expires' do
    allow(meetings_runner).to receive(:get_meeting).and_return(result: meeting)
    storage.invalidate_reader(reader_key: reader_key, resource_path: meeting_path)
    expect(absorber.absorb(context: { token: token, meeting_id: 'meeting-abc' })).to include(success: false, partial: true, chunks: 0)
    expect(published).to eq([])
  end

  it 'retains insights even when there are no action items' do
    insight['actionItems'] = []
    persist(path: insight_path, body: insight)
    absorb
    projection = published.find { |item| item[:content_type] == 'meeting_insight' }
    expect(Legion::JSON.load(projection[:content])).to include(meetingNotes: [{ title: 'Decision', text: 'Ship next week' }])
  end

  it 'does not publish to a different process principal' do
    allow(Legion::Identity::Process).to receive(:db_principal_id).and_return(99)
    expect(absorb).to include(success: false, partial: true, chunks: 0)
    expect(published).to eq([])
  end

  it 'does not derive from sources observed only by another reader' do
    storage.invalidate_reader(reader_key: reader_key)
    storage.record_reader(token_hash: Digest::SHA256.hexdigest(token), reader_key: 'other-reader',
                          tenant_id: 'tenant', subject_id: 'owner', subject_kind: 'user', expires_at: Time.now + 300)
    expect(absorb).to include(success: false, partial: true, chunks: 0)
    expect(published).to eq([])
  end

  it 'does not publish when the token reader has been revoked' do
    storage.invalidate_reader(reader_key: reader_key)
    expect(absorb).to include(success: false)
    expect(published).to eq([])
  end

  it 'does not substitute unpersisted transcript bytes for the durable representation' do
    allow(transcripts_runner).to receive(:get_transcript_content).and_return(result: 'unpersisted replacement')
    expect(absorb).to include(success: false, partial: true, chunks: 2)
    expect(published.map { |item| item[:content_type] }).not_to include('meeting_transcript')
    expect(storage.read_resources(reader_key: reader_key, kind: 'transcript')[:resources].first[:body]).to eq(transcript)
  end

  it 'does not publish content belonging to a different meeting path with the same transcript ID' do
    storage.invalidate_reader(reader_key: reader_key, resource_path: transcript_path)
    persist(path: '/me/onlineMeetings/other-meeting/transcripts/tr-1/content', body: transcript)
    absorb
    expect(published.map { |item| item[:content_type] }).not_to include('meeting_transcript')
  end

  it 'never repeats an uncertain Apollo publication and retains the durable source' do
    attempts = 0
    allow(absorber).to receive(:absorb_to_knowledge) do |**payload|
      attempts += 1 if payload[:content_type] == 'meeting_transcript'
      raise IOError, 'Apollo unavailable' if payload[:content_type] == 'meeting_transcript'

      published << payload
      { success: true }
    end
    expect(absorb).to include(success: false, partial: true, chunks: 2)
    expect(claim_status(path: transcript_path, body: transcript)).to eq('unknown')
    expect(absorb).to include(success: false, partial: true, chunks: 0, skipped: 2)
    expect(attempts).to eq(1)
    expect(storage.read_resources(reader_key: reader_key, kind: 'transcript')[:resources].first[:body]).to eq(transcript)
  end

  it 'keeps raw insights available and never replays explicitly rejected projections' do
    attempts = 0
    allow(absorber).to receive(:absorb_to_knowledge) do
      attempts += 1
      { success: false, error: :ingest_not_acknowledged }
    end
    storage.invalidate_reader(reader_key: reader_key, resource_path: insight_path)
    allow(insights_runner).to receive(:list_meeting_ai_insights) do
      persist(path: insight_path, body: insight)
      { result: { 'value' => [insight] } }
    end

    expect(absorb).to include(success: false, partial: true, chunks: 0)
    expect(claim_status(path: transcript_path, body: transcript)).to eq('failed')
    expect(claim_status(path: insight_path, body: insight)).to eq('failed')
    expect(absorb).to include(success: false, chunks: 0)
    expect(attempts).to eq(2)
    expect(storage.read_resources(reader_key: reader_key, kind: 'meeting_insight')[:resources].first[:body]).to eq(insight)
  end

  it 'does not count unavailable participant ingestion as acknowledged' do
    allow(absorber).to receive(:absorb_raw).and_return(success: false, error: :backend_unavailable)
    expect(absorb).to include(success: false, partial: true, chunks: 2)
    expect(claim_status(path: meeting_path, body: meeting)).to eq('failed')
    expect(storage.read_resources(reader_key: reader_key, kind: 'meeting')[:resources].first[:body]).to eq(meeting)
  end

  it 'marks an unacknowledged return unknown instead of replaying it' do
    attempts = 0
    allow(absorber).to receive(:absorb_raw) do
      attempts += 1
      nil
    end
    expect(absorb).to include(success: false, chunks: 2)
    expect(claim_status(path: meeting_path, body: meeting)).to eq('unknown')
    expect(absorb).to include(success: false, chunks: 0)
    expect(attempts).to eq(1)
  end

  it 'rechecks reader ownership after claiming and before any publication' do
    allow(storage).to receive(:claim_projection).and_wrap_original do |original, **args|
      result = original.call(**args)
      allow(Legion::Identity::Process).to receive(:db_principal_id).and_return(99)
      result
    end
    expect(absorb).to include(success: false, chunks: 0)
    expect(published).to eq([])
    expect(claim_status(path: transcript_path, body: transcript)).to eq('failed')
  end

  it 'rechecks the exact source version after claiming' do
    allow(storage).to receive(:claim_projection).and_wrap_original do |original, **args|
      result = original.call(**args)
      persist(path: transcript_path, body: 'a newer transcript')
      result
    end
    expect(absorb).to include(success: false, chunks: 2)
    expect(published.map { |item| item[:content_type] }).not_to include('meeting_transcript')
    expect(claim_status(path: transcript_path, body: transcript)).to eq('failed')
  end

  it 'treats empty successful collections as absent, not retrieval failures' do
    allow(transcripts_runner).to receive(:list_transcripts).and_return(result: { 'value' => [] })
    allow(insights_runner).to receive(:list_meeting_ai_insights).and_return(result: { 'value' => [] })
    expect(absorb).to include(success: true, partial: false, chunks: 1)
  end

  it 'reports retrieval failure while retaining and publishing other available sources' do
    allow(transcripts_runner).to receive(:list_transcripts).and_return(result: { 'error' => { 'code' => 'Forbidden' } })
    expect(absorb).to include(success: false, partial: true, chunks: 2)
    expect(published.map { |item| item[:content_type] }).to contain_exactly('meeting_insight', 'meeting_participants')
  end

  it 'does not report partially fetched transcript or insight collections as complete' do
    allow(transcripts_runner).to receive(:list_transcripts)
      .and_return(result: { 'value' => [{ 'id' => 'tr-1' }], '@odata.nextLink' => 'https://graph.microsoft.com/transcripts?page=2' })
    allow(insights_runner).to receive(:list_meeting_ai_insights)
      .and_return(result: { 'value' => [insight], '@odata.nextLink' => 'https://graph.microsoft.com/insights?page=2' })
    expect(absorb).to include(success: false, partial: true, chunks: 3,
                              errors: include('transcripts_incomplete', 'insights_incomplete'))
  end

  it 'reports failure when publication succeeds but its terminal claim cannot be stored' do
    allow(storage).to receive(:finish_projection).and_return(success: false)
    expect(absorb).to include(success: false, partial: true, chunks: 3)
    expect(absorb).to include(success: false, chunks: 0)
    expect(published.size).to eq(3)
  end

  it 'rejects unresolved or unidentified meetings without publishing' do
    allow(meetings_runner).to receive(:get_meeting_by_join_url).and_return(result: { 'value' => [{ 'subject' => 'No ID' }] })
    expect(absorb).to include(success: false)
    expect(published).to eq([])
  end

  describe 'URL pattern matching' do
    let(:matcher) { Legion::Extensions::Absorbers::Matchers::Url }

    it 'recognizes meeting links without treating channel links as meetings' do
      matches = ->(input) { described_class.patterns.any? { |pattern| matcher.match?(pattern[:value], input) } }
      expect(matches.call('https://teams.microsoft.com/l/meetup-join/19%3ameeting_abc123')).to be true
      expect(matches.call('https://tenant.teams.microsoft.com/meet/abc123')).to be true
      expect(matches.call('https://teams.microsoft.com/l/chat/19:meeting_abc123')).to be true
      expect(matches.call('https://teams.microsoft.com/l/channel/general')).to be false
    end
  end
end
