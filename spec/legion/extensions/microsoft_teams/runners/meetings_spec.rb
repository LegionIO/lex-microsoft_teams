# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions::MicrosoftTeams::Runners::Meetings do
  let(:runner) { Object.new.extend(described_class) }
  let(:requests) { [] }
  let(:responses) { {} }
  let(:connection) do
    Faraday.new(url: 'https://graph.microsoft.com/v1.0') do |faraday|
      faraday.response :json
      faraday.adapter :test do |stub|
        stub.get(%r{\A/v1\.0/}) do |env|
          requests << env
          status, body = responses.fetch(env.url.path)
          [status, { 'Content-Type' => 'application/json' }, Legion::JSON.dump(body)]
        end
      end
    end
  end

  before { allow(runner).to receive(:graph_connection).and_return(connection) }

  it 'does not turn a rejected HTTP response into a successful meeting lookup' do
    responses['/v1.0/me/onlineMeetings/m1'] = [403, { 'id' => 'm1' }]
    expect(runner.get_meeting(meeting_id: 'm1')).to include(success: false, status: 403)
  end

  it 'escapes apostrophes in a join URL rather than changing the OData filter' do
    responses['/v1.0/me/onlineMeetings'] = [200, { 'value' => [{ 'id' => 'm1' }] }]
    runner.get_meeting_by_join_url(join_url: "https://teams.microsoft.com/meet/O'Brien")
    expect(requests.first.params['$filter']).to eq("joinWebUrl eq 'https://teams.microsoft.com/meet/O''Brien'")
  end

  it 'resolves an encoded chat ID through its authoritative join URL, not its thread ID' do
    responses['/v1.0/chats/thread%2Fpart%40thread.v2'] = [200, { 'onlineMeetingInfo' => { 'joinWebUrl' => 'https://teams.microsoft.com/meet/join' } }]
    responses['/v1.0/me/onlineMeetings'] = [200, { 'value' => [{ 'id' => 'authoritative-meeting-id' }] }]
    expect(runner.resolve_meeting(chat_thread_id: 'thread/part@thread.v2')).to include(result: { 'id' => 'authoritative-meeting-id' })
    expect(requests.last.params['$filter']).to eq("joinWebUrl eq 'https://teams.microsoft.com/meet/join'")
  end

  it 'does not resolve meeting-shaped data from a rejected join lookup' do
    responses['/v1.0/me/onlineMeetings'] = [403, { 'value' => [{ 'id' => 'not-authorized' }] }]
    expect(runner.resolve_meeting(join_url: 'https://teams.microsoft.com/meet/join')).to include(success: false, status: 403)
  end

  it 'does not follow join metadata from an unauthorized chat' do
    responses['/v1.0/chats/thread'] = [403, { 'onlineMeetingInfo' => { 'joinWebUrl' => 'https://teams.microsoft.com/meet/join' } }]
    expect(runner.resolve_meeting(chat_thread_id: 'thread')).to include(success: false, status: 403)
    expect(requests.map { |request| request.url.path }).to eq(['/v1.0/chats/thread'])
  end
end
