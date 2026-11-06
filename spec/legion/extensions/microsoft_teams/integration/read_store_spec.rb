# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/microsoft_teams/faraday/read_store'

RSpec.describe Legion::Extensions::MicrosoftTeams::Faraday::ReadStore do
  let(:storage) { Legion::Extensions::MicrosoftTeams::Runners::Storage }
  let(:stubs) { Faraday::Adapter::Test::Stubs.new }
  let(:readers) { { Digest::SHA256.hexdigest('accepted-token') => { reader_key: 'accepted-reader' } } }
  let(:snapshot) { { hit: true, status: 200, headers: {}, body: { 'content' => 'previously private' } } }

  before do
    described_class::DENIED_TOKENS.clear
    allow(storage).to receive(:reader_context) { |token_hash:| readers.fetch(token_hash, {}) }
    allow(storage).to receive(:read_response) { |**| snapshot }
    allow(storage).to receive(:record_reader) do |token_hash:, **context|
      readers[token_hash] = context
      { success: true }
    end
    allow(storage).to receive(:record_response) do |body:, **|
      snapshot[:body] = body
      { success: true }
    end
    allow(storage).to receive(:invalidate_reader).and_return(success: true)
  end

  after { described_class::DENIED_TOKENS.clear }

  def connection(token: 'accepted-token', refresh: false)
    Faraday.new(url: 'https://graph.microsoft.com/v1.0') do |builder|
      builder.headers['Authorization'] = "Bearer #{token}"
      builder.use described_class, configuration: { enabled: true, authorization_ttl: 300 }, refresh: refresh
      builder.response :json
      builder.adapter :test, stubs
    end
  end

  it 'does not unlock a cached private body for a new credential with forged account claims' do
    claims = Base64.urlsafe_encode64(Legion::JSON.dump({ tid: 'tenant', oid: 'owner', scp: 'Chat.Read' }), padding: false)
    forged = "header.#{claims}.unverified"
    stubs.get('/v1.0/me') { [403, { 'Content-Type' => 'application/json' }, '{"error":"denied"}'] }

    response = connection(token: forged).get('me')

    expect(response.status).to eq(403)
    expect(response.body).to eq('error' => 'denied')
    expect(response.headers['x-legion-source-persisted']).to eq('false')
  end

  it 'does not revive cached access after a denial that could not be saved until live reauthorization succeeds' do
    allow(storage).to receive(:invalidate_reader).and_return(success: false)
    requests = 0
    stubs.get('/v1.0/me') do
      requests += 1
      [403, { 'Content-Type' => 'application/json' }, '{"error":"denied"}']
    end

    expect(connection(refresh: true).get('me').status).to eq(403)
    expect(connection.get('me').status).to eq(403)
    expect(requests).to eq(2)

    allow(storage).to receive(:invalidate_reader).and_return(success: true)
    stubs.get('/v1.0/me') do
      requests += 1
      [200, { 'Content-Type' => 'application/json' }, '{"content":"currently authorized"}']
    end

    expect(connection.get('me').body).to eq('content' => 'currently authorized')
    expect(connection.get('me').body).to eq('content' => 'currently authorized')
    expect(requests).to eq(3)
  end

  it 'does not acknowledge a successful read when durable source capture fails' do
    allow(storage).to receive(:record_response).and_return(success: false, error: 'store_unavailable')
    stubs.get('/v1.0/me') { [200, { 'Content-Type' => 'application/json' }, '{"id":"owner"}'] }

    expect { connection(refresh: true).get('me') }.to raise_error(Legion::Extensions::MicrosoftTeams::Errors::PersistenceFailed)
  end

  it 'preserves upstream mutation success without resending when local capture fails' do
    allow(storage).to receive(:record_response).and_return(success: false, error: 'store_unavailable')
    requests = 0
    stubs.post('/v1.0/chats/chat/messages') do
      requests += 1
      [201, { 'Content-Type' => 'application/json' }, '{"id":"sent-once"}']
    end

    response = connection.post('chats/chat/messages', 'hello')

    expect(response.status).to eq(201)
    expect(response.body).to eq('id' => 'sent-once')
    expect(response.headers['x-legion-source-persisted']).to eq('false')
    expect(requests).to eq(1)
  end
end
