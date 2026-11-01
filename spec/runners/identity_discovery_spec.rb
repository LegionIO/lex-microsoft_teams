# frozen_string_literal: true

require 'spec_helper'
require 'sequel'
require 'sqlite3'
require 'tempfile'
require 'legion/data'
require 'legion/data/models/identity/model_helpers'
require 'legion/extensions/microsoft_teams/runners/identity_discovery'

RSpec.describe Legion::Extensions::MicrosoftTeams::Runners::IdentityDiscovery do
  let(:tenant) { '11111111-1111-1111-1111-111111111111' }
  let(:object_id) { '22222222-2222-2222-2222-222222222222' }
  let(:profile) { { 'userId' => object_id, 'displayName' => 'Jeff Smith', 'mail' => 'jeff@example.com' } }
  let(:reader) { 'bob-delegated-reader' }

  before do
    @database_file = Tempfile.new(['teams-identity-discovery', '.sqlite3'])
    @db = Sequel.sqlite(@database_file.path, max_connections: 4, timeout: 5000)
    @db.create_table(:identity_providers) do
      primary_key :id
      String :uuid, null: false, unique: true
      String :name, unique: true
      String :provider_type
      String :facing
      String :source
      TrueClass :enabled, default: true
      DateTime :created_at, null: false, default: Sequel::CURRENT_TIMESTAMP
      DateTime :updated_at, null: false, default: Sequel::CURRENT_TIMESTAMP
    end
    @db.create_table(:identity_principals) do
      primary_key :id
      String :uuid, null: false, unique: true
      String :canonical_name
      String :kind
      String :display_name
      TrueClass :active, default: true
      DateTime :last_seen_at
      DateTime :created_at, null: false, default: Sequel::CURRENT_TIMESTAMP
      DateTime :updated_at, null: false, default: Sequel::CURRENT_TIMESTAMP
      unique %i[canonical_name kind]
    end
    @db.create_table(:identities) do
      primary_key :id
      String :uuid, null: false, unique: true
      foreign_key :principal_id, :identity_principals
      foreign_key :provider_id, :identity_providers
      String :provider_identity_key
      String :profile_ciphertext
      TrueClass :active, default: true
      DateTime :last_authenticated_at
      DateTime :created_at, null: false, default: Sequel::CURRENT_TIMESTAMP
      DateTime :updated_at, null: false, default: Sequel::CURRENT_TIMESTAMP
      unique %i[principal_id provider_id provider_identity_key]
    end
    { Provider: :identity_providers, Principal: :identity_principals, Identity: :identities }.each do |name, table|
      model = Class.new(Sequel::Model(@db[table]))
      model.include(Legion::Data::Model::Identity::ModelHelpers)
      stub_const("Legion::Data::Model::Identity::#{name}", model)
    end
    allow(Legion::Data).to receive(:connected?).and_return(true)
    allow(Legion::Data::Connection).to receive(:sequel).and_return(@db)
  end

  after do
    @db.disconnect
    @database_file.close!
  end

  def observe(profile: self.profile, tenant_id: tenant, reader_key: reader)
    described_class.observe_person(profile: profile, tenant_id: tenant_id, reader_key: reader_key)
  end

  it 'creates one shared subject without authenticating it or storing a reader credential/profile' do
    first = observe
    repeated = observe(reader_key: 'another-observer')

    expect(repeated[:identity_id]).to eq(first[:identity_id])
    expect(repeated[:principal_id]).to eq(first[:principal_id])
    expect(@db[:identities].first).to include(provider_identity_key: "#{tenant}:#{object_id}",
                                              last_authenticated_at: nil, profile_ciphertext: nil)
    expect(@db[:identity_principals].first).to include(canonical_name: "entra:#{tenant}:#{object_id}", last_seen_at: nil)
    expect(@db[:identities].count).to eq(1)
  end

  it 'reuses an authenticated subject even after its human name changes' do
    first = observe
    authenticated_at = Time.utc(2026, 10, 30).getlocal
    @db[:identities].where(id: first[:identity_id]).update(last_authenticated_at: authenticated_at)
    @db[:identity_principals].where(id: first[:principal_id]).update(canonical_name: 'previous-login-name')

    updated = observe(profile: profile.merge('displayName' => 'Jeff Updated'))

    expect(updated).to include(identity_id: first[:identity_id], principal_id: first[:principal_id], display_name: 'Jeff Updated')
    expect(@db[:identities].first[:last_authenticated_at]).to eq(authenticated_at)
  end

  it 'does not merge matching names and object IDs from different tenants' do
    first = observe
    second = observe(tenant_id: '33333333-3333-3333-3333-333333333333')

    expect(second[:principal_id]).not_to eq(first[:principal_id])
    expect(second[:identity_id]).not_to eq(first[:identity_id])
  end

  it 'keeps missing-tenant and opaque people/member IDs unresolved' do
    expect(observe(tenant_id: nil)[:identity_id]).to be_nil
    expect(observe(profile: { 'id' => object_id, '@odata.type' => '#microsoft.graph.person' })[:identity_id]).to be_nil
    expect(observe(profile: { 'id' => object_id, '@odata.type' => '#microsoft.graph.aadUserConversationMember' })[:identity_id]).to be_nil
    expect(@db[:identities].count).to eq(0)
  end

  it 'refuses a conflicting tenant assertion rather than guessing its account' do
    result = observe(profile: profile.merge('tenantId' => '33333333-3333-3333-3333-333333333333'))

    expect(result).to include(identity_id: nil, principal_id: nil, unresolved: :unknown_subject)
    expect(@db[:identities].count).to eq(0)
  end

  it 'refuses a provider key already linked to multiple principals' do
    first = observe
    other = Legion::Data::Model::Identity::Principal.create(canonical_name: 'conflicting-user', kind: 'human').id
    row = @db[:identities].first
    Legion::Data::Model::Identity::Identity.create(principal_id: other, provider_id: row[:provider_id],
                                                   provider_identity_key: row[:provider_identity_key])

    expect(observe).to include(identity_id: nil, principal_id: nil, unresolved: :conflicting_principals)
    expect(@db[:identities].where(id: first[:identity_id]).first[:last_authenticated_at]).to be_nil
  end

  it 'serializes concurrent first discoveries without authenticating the observed account' do
    ready = Queue.new
    start = Queue.new
    person_profile = profile
    tenant_id = tenant
    workers = Array.new(4) do |index|
      Thread.new do
        ready << true
        start.pop
        described_class.observe_person(profile: person_profile, tenant_id: tenant_id, reader_key: "reader-#{index}")
      end
    end
    4.times { ready.pop }
    4.times { start << true }
    results = workers.map(&:value)

    expect(results.map { |result| result[:identity_id] }.uniq).to eq([@db[:identities].get(:id)])
    expect(results.map { |result| result[:principal_id] }.uniq).to eq([@db[:identity_principals].get(:id)])
    expect(@db[:identities].count).to eq(1)
    expect(@db[:identity_principals].count).to eq(1)
    expect(@db[:identities].get(:last_authenticated_at)).to be_nil
    expect(@db[:identity_principals].get(:last_seen_at)).to be_nil
  end
end
