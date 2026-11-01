# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions::MicrosoftTeams::Runners::Transcripts do
  let(:runner) { Object.new.extend(described_class) }
  let(:requests) { [] }
  let(:responses) { [] }
  let(:connection) do
    Faraday.new(url: 'https://graph.microsoft.com/v1.0') do |faraday|
      faraday.response :json, content_type: /json/
      faraday.adapter :test do |stub|
        stub.get(%r{\A/v1\.0/}) do |env|
          requests << env
          responses.shift || raise('Unexpected Graph request')
        end
      end
    end
  end

  before { allow(runner).to receive(:graph_connection).and_return(connection) }

  it 'preserves full VTT bytes without truncation or JSON decoding' do
    transcript = "WEBVTT\n\n00:00:00.000 --> 00:00:01.000\n<v Alice>#{'long transcript ' * 1000}\n"
    responses << [200, { 'Content-Type' => 'text/vtt' }, transcript]
    expect(runner.get_transcript_content(user_id: 'u1', meeting_id: 'm1', transcript_id: 't1'))
      .to include(success: true, status: 200, result: transcript)
    expect(requests.first.request_headers['Accept']).to eq('text/vtt')
  end

  it 'preserves binary DOCX data with its distinct representation' do
    document = "PK\x03\x04\x00\xFF".b
    content_type = 'application/vnd.openxmlformats-officedocument.wordprocessingml.document'
    responses << [200, { 'Content-Type' => content_type }, document]
    expect(runner.get_transcript_content(user_id: 'u1', meeting_id: 'm1', transcript_id: 't1', format: :docx))
      .to include(success: true, result: document)
    expect(requests.first.request_headers['Accept']).to eq(content_type)
  end

  it 'reports a later HTTP failure without discarding the successfully acquired page or resume cursor' do
    next_link = 'https://graph.microsoft.com/v1.0/users/u1/onlineMeetings/m1/transcripts?$skiptoken=opaque%2Btoken%3D'
    responses << [200, { 'Content-Type' => 'application/json' }, Legion::JSON.dump({ 'value' => [{ 'id' => 't1' }], '@odata.nextLink' => next_link })]
    responses << [403, { 'Content-Type' => 'application/json' }, Legion::JSON.dump({ 'error' => { 'code' => 'Forbidden' } })]
    expect(runner.list_transcripts(user_id: 'u1', meeting_id: 'm1', max_pages: 3))
      .to include(success: false, partial: true, status: 403, result: { 'value' => [{ 'id' => 't1' }], '@odata.nextLink' => next_link })
    expect(requests.last.params['$skiptoken']).to eq('opaque+token=')
  end

  it 'does not report a transcript-shaped error response as successful content' do
    responses << [403, { 'Content-Type' => 'text/vtt' }, "WEBVTT\nnot authorized"]
    expect(runner.get_transcript_content(user_id: 'u1', meeting_id: 'm1', transcript_id: 't1')).to include(success: false, status: 403)
  end

  it 'rejects unsupported representations before sending a request' do
    expect do
      runner.get_transcript_content(user_id: 'u1', meeting_id: 'm1', transcript_id: 't1', format: :pdf)
    end.to raise_error(KeyError)
    expect(requests).to eq([])
  end
end
