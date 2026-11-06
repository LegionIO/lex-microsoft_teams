# frozen_string_literal: true

require 'spec_helper'
require 'sequel'
require 'sqlite3'
require 'legion/data'
require 'legion/extensions/microsoft_teams/runners/storage'
require 'legion/extensions/microsoft_teams/runners/identity_discovery'

RSpec.describe Legion::Extensions::MicrosoftTeams::Runners::Storage do
  let(:reader) { 'tenant:bob:delegated:chat.read' }
  let(:tenant) { '11111111-1111-1111-1111-111111111111' }
  let(:user_id) { '22222222-2222-2222-2222-222222222222' }
  let(:source_root) { File.expand_path('../../lib/legion/extensions/microsoft_teams/data', __dir__) }

  before do
    @db = Sequel.sqlite
    Sequel.extension :migration
    Sequel::Migrator.run(@db, File.join(source_root, 'migrations'))
    allow(Legion::Data).to receive(:connected?).and_return(true)
    allow(Legion::Data::Connection).to receive(:sequel).and_return(@db)
    allow(Legion::Cache).to receive(:connected?).and_return(false)
    stub_const('Legion::Extensions::MicrosoftTeams::Data::Model', Module.new)
    Dir.glob(File.join(source_root, 'models/*.rb')).each { |path| load path }
    allow(Legion::Extensions::MicrosoftTeams::Runners::IdentityDiscovery).to receive(:observe_person) do |profile:, **|
      oid = profile['userId']
      { identity_id: oid ? 1 : nil, principal_id: oid ? 10 : nil, external_id: oid,
        display_name: profile['displayName'], email: profile['mail'] }
    end
  end

  after { @db.disconnect }

  def capture(path:, body:, reader_key: reader, method: 'GET', representation_key: '', status: 200, **)
    described_class.record_response(request_url: "https://graph.microsoft.com/v1.0/#{path}", method: method,
                                    reader_key: reader_key, tenant_id: tenant, body: body, status: status,
                                    representation_key: representation_key, **)
  end

  def source_message(id:, content: 'same content', created: '2026-10-30T10:00:00Z', modified: '2026-10-30T10:00:00Z', **extra)
    { 'id' => id, 'createdDateTime' => created, 'lastModifiedDateTime' => modified,
      'body' => { 'content' => content, 'contentType' => 'html' },
      'from' => { 'user' => { 'id' => user_id, 'displayName' => 'Jeff Smith' } } }.merge(extra.transform_keys(&:to_s))
  end

  def conversation_id(external_id: 'chat')
    @db[:teams_source_conversations].where(external_id: external_id).get(:id)
  end

  def messages(reader_key: reader, external_id: 'chat', **)
    described_class.read_messages(reader_key: reader_key, conversation_id: conversation_id(external_id: external_id), **)
  end

  it 'converges repeated native IDs without merging identical text or colliding containers' do
    body = { 'value' => [source_message(id: 'first'), source_message(id: 'second')] }
    2.times { expect(capture(path: 'chats/chat/messages', body: body)).to include(success: true) }
    expect(capture(path: 'chats/other/messages', body: { 'value' => [source_message(id: 'first')] })).to include(success: true)

    expect(messages[:messages].map { |row| row[:source_id] }).to eq(%w[first second])
    expect(messages(external_id: 'other')[:messages].map { |row| row[:source_id] }).to eq(['first'])
    expect(@db[:teams_source_messages].count).to eq(3)
  end

  it 'orders by source creation rather than reaction update and refuses stale edits and resurrection' do
    capture(path: 'chats/chat/messages', body: { 'value' => [source_message(id: 'older', modified: '2026-10-31T15:00:00Z'),
                                                             source_message(id: 'later', created: '2026-10-31T10:00:00Z')] })
    expect(messages(limit: 1)[:messages].map { |row| row[:source_id] }).to eq(['later'])
    capture(path: 'chats/chat/messages/older', body: source_message(id: 'older', content: 'stale edit'))
    expect(messages[:messages].find { |row| row[:source_id] == 'older' }[:body]).to eq('same content')

    capture(path: 'chats/chat/messages/older', body: { 'id' => 'older', 'deletedDateTime' => '2026-10-31T16:00:00Z' })
    capture(path: 'chats/chat/messages/older', body: source_message(id: 'older', content: 'resurrection'))
    expect(messages[:messages].map { |row| row[:source_id] }).to eq(['later'])
  end

  it 'keeps each authorized representation private even when source and principal identities are shared' do
    other_reader = 'tenant:jeff:delegated:chat.read'
    capture(path: 'chats/chat/messages', body: { 'value' => [source_message(id: 'first', content: 'Bob-only representation')] })
    expect(messages(reader_key: other_reader)[:messages]).to eq([])

    capture(path: 'chats/chat/messages', reader_key: other_reader,
            body: { 'value' => [source_message(id: 'first', content: 'Jeff-specific redaction')] })
    expect(messages[:messages].first[:body]).to eq('Bob-only representation')
    expect(messages(reader_key: other_reader)[:messages].first[:body]).to eq('Jeff-specific redaction')
    expect(@db[:teams_source_messages].count).to eq(1)
  end

  it 'invalidates responses, query access and derived lineage immediately after denial' do
    path = 'chats/chat/messages'
    capture(path: path, body: { 'value' => [source_message(id: 'first')] })
    url = "https://graph.microsoft.com/v1.0/#{path}"
    expect(described_class.read_response(request_url: url, reader_key: reader)).to include(hit: true)
    expect(described_class.authorized_sources(reader_key: reader, source_paths: ["#{path}/first"])[:authorized])
      .to eq(['/chats/chat/messages/first'])

    expect(described_class.invalidate_reader(reader_key: reader, resource_path: path)).to include(success: true)
    expect(described_class.read_response(request_url: url, reader_key: reader)).to eq(hit: false)
    expect(messages[:messages]).to eq([])
    expect(described_class.authorized_sources(reader_key: reader, source_paths: ["#{path}/first"])[:authorized]).to eq([])
  end

  it 'does not erase complete source bodies with partial PATCH replies or serve their previous snapshots' do
    capture(path: 'chats/chat/messages', body: { 'value' => [source_message(id: 'first', content: '<b>original</b>')] })
    expect(capture(path: 'chats/chat/messages/first', method: 'PATCH', body: { 'id' => 'first' })).to include(success: true)

    expect(@db[:teams_source_messages].first[:body]).to eq('original')
    expect(messages[:messages]).to eq([])
    expect(described_class.read_response(request_url: 'https://graph.microsoft.com/v1.0/chats/chat/messages', reader_key: reader))
      .to eq(hit: false)
  end

  it 'never claims durable coverage after failed responses, transaction rollback or Data outage' do
    expect(capture(path: 'chats/chat/messages', body: { 'error' => 'denied' }, status: 403)).to include(success: false)
    expect(described_class.record_sync(reader_key: reader, resource_path: 'chats/chat/messages', complete: true)).to include(success: false)
    allow(Legion::Extensions::MicrosoftTeams::Runners::IdentityDiscovery).to receive(:observe_person).and_raise(IOError, 'identity unavailable')
    expect(capture(path: 'chats/chat/messages', body: { 'value' => [source_message(id: 'first')] })).to include(success: false)
    expect(@db[:teams_source_responses].count).to eq(0)
    expect(@db[:teams_source_conversations].count).to eq(0)

    allow(Legion::Data).to receive(:connected?).and_return(false)
    expect(described_class.record_sync(reader_key: reader, resource_path: 'chats/chat/messages', complete: true)).to include(success: false)
    expect(described_class.reader_context(token_hash: 'a' * 64)).to eq({})
  end

  it 'distinguishes incomplete pagination from a durably empty complete collection' do
    next_link = 'https://graph.microsoft.com/v1.0/chats/chat/messages?opaque=next'
    capture(path: 'chats/chat/messages', body: { 'value' => [], '@odata.nextLink' => next_link })
    expect(messages[:coverage]).to include(complete: false, next_link: next_link)
    capture(path: 'chats/chat/messages?opaque=next', body: { 'value' => [] })
    expect(messages[:coverage]).to include(complete: false)
    expect(described_class.record_sync(reader_key: reader, resource_path: 'chats/chat/messages', complete: true)).to include(success: true)
    expect(messages).to include(messages: [], coverage: include(complete: true, stale: false))
  end

  it 'joins wire-encoded cursor pages without conflating different opaque token values' do
    next_link = 'https://graph.microsoft.com/v1.0/chats/chat/messages?$skiptoken=opaque%2Btoken%3D'
    capture(path: 'chats/chat/messages', body: { 'value' => [source_message(id: 'first')], '@odata.nextLink' => next_link })
    capture(path: 'chats/chat/messages?%24skiptoken=opaque%2Btoken%3D', body: { 'value' => [source_message(id: 'second')] })
    described_class.record_sync(reader_key: reader, resource_path: 'chats/chat/messages', complete: true)
    expect(messages).to include(coverage: include(complete: true, stale: false))
    expect(messages[:messages].map { |row| row[:source_id] }).to contain_exactly('first', 'second')
    expect(described_class.read_response(reader_key: reader, request_url: next_link)).to include(hit: true)
    different_token = next_link.sub('%2B', '+')
    expect(described_class.read_response(reader_key: reader, request_url: different_token)).to include(hit: false)
  end

  it 'removes absent current memberships without erasing participants from another reader' do
    member = { 'id' => 'opaque-member', 'userId' => user_id, 'displayName' => 'Smith, Jeff', 'email' => 'jeff@example.com' }
    capture(path: 'me/chats', body: { 'value' => [{ 'id' => 'chat', 'chatType' => 'oneOnOne', 'members' => [member] }] })
    capture(path: 'me/chats', reader_key: 'other', body: { 'value' => [{ 'id' => 'chat', 'chatType' => 'oneOnOne', 'members' => [member] }] })
    expect(described_class.find_people(reader_key: reader, query: 'Jeff Smith')[:people]).to include(include(display_name: 'Smith, Jeff'))
    capture(path: 'chats/chat/members', body: { 'value' => [] })
    expect(described_class.find_people(reader_key: reader, query: 'jeff@example.com')[:people]).to eq([])
    expect(described_class.find_people(reader_key: 'other', query: 'Jeff Smith')[:people]).to include(include(external_id: user_id))
  end

  it 'keeps local accounts distinct and honors source revisions and timestamp-free tombstones' do
    local = { thread_id: 'chat', message_id: 'first', source_sequence: 10, content: 'local body', sender: 'Jeff', deleted: false }
    expect(described_class.record_local_messages(messages: [local], reader_key: 'local:account-one')).to include(success: true)
    expect(described_class.record_local_messages(messages: [local.merge(source_sequence: 11, deleted: true)], reader_key: 'local:account-one'))
      .to include(success: true)
    described_class.record_local_messages(messages: [local], reader_key: 'local:account-one')
    described_class.record_local_messages(messages: [local], reader_key: 'local:account-two')
    rows = @db[:teams_source_messages].all
    expect(rows.count { |row| row[:tombstoned] }).to eq(1)
    expect(rows.count { |row| !row[:tombstoned] }).to eq(1)
    expect(rows.map { |row| row[:deleted_at] }).to eq([nil, nil])
  end

  it 'preserves transcript formats and reader-specific speaker cues without creating chat messages' do
    path = 'users/user/onlineMeetings/meeting/transcripts/transcript/content'
    vtt = "WEBVTT\n\n00:00:01.000 --> 00:00:02.500\n<v Jeff>Hello &amp; goodbye</v>\n"
    unattributed = "WEBVTT\n\n00:00:01.000 --> 00:00:02.500\nHello &amp; goodbye\n"
    binary = "PK\x00\xFF".b
    capture(path: path, body: vtt, representation_key: 'text/vtt', headers: { 'content-type' => 'text/vtt' })
    capture(path: path, body: unattributed, reader_key: 'other', representation_key: 'text/vtt')
    capture(path: path, body: binary, representation_key: 'docx')
    resources = described_class.read_resources(reader_key: reader, kind: 'transcript')[:resources]
    expect(resources.map { |row| row[:body] }).to contain_exactly(vtt, binary)
    vtt_resource = resources.find { |row| row[:representation_key] == 'text/vtt' }
    segments = described_class.read_transcript_segments(reader_key: reader, artifact_id: vtt_resource[:id])
    expect(segments).to include(format_supported: true, segments: [include(speaker: 'Jeff', speaker_identity_id: nil,
                                                                           content: 'Hello & goodbye', start_ms: 1000, end_ms: 2500)])
    other = described_class.read_transcript_segments(reader_key: 'other', artifact_id: vtt_resource[:id])
    expect(other[:segments]).to contain_exactly(include(speaker: nil, content: 'Hello & goodbye'))
    expect(@db[:teams_source_messages].count).to eq(0)
    expect(described_class.read_response(request_url: "https://graph.microsoft.com/v1.0/#{path}", reader_key: reader,
                                         representation_key: 'docx')[:body]).to eq(binary)
  end

  it 'links transcript resources only through this reader observed meeting chatInfo' do
    capture(path: 'users/user/onlineMeetings/meeting', body: { 'id' => 'meeting', 'chatInfo' => { 'threadId' => 'meeting-chat' } })
    capture(path: 'users/user/onlineMeetings/meeting/transcripts', body: { 'value' => [{ 'id' => 'transcript' }] })
    capture(path: 'users/user/onlineMeetings/meeting/transcripts', reader_key: 'other', body: { 'value' => [{ 'id' => 'transcript' }] })
    id = conversation_id(external_id: 'meeting-chat')
    expect(described_class.read_resources(reader_key: reader, kind: 'transcript', conversation_id: id)[:resources])
      .to include(include(external_id: 'transcript', conversation_id: id))
    expect(described_class.read_resources(reader_key: 'other', kind: 'transcript', conversation_id: id)[:resources]).to eq([])
  end

  it 'makes projection replay claims durable and never releases an unknown send outcome' do
    args = { reader_key: reader, source_key: 'chats/chat/messages/first', projection: 'bot_direct' }
    expect(described_class.claim_projection(**args)).to include(success: true, claimed: true)
    expect(described_class.finish_projection(**args, status: 'unknown', error: 'connection lost after send')).to include(success: true)
    expect(described_class.claim_projection(**args)).to include(success: true, claimed: false, status: 'unknown')
    expect(described_class.claim_projection(**args, reader_key: 'other')).to include(success: true, claimed: true)
  end

  it 'scopes channel replies by native parent and returns an observed ancestor without crossing readers' do
    roots = [source_message(id: 'root-one', created: '2026-10-29T10:00:00Z'),
             source_message(id: 'root-two', created: '2026-10-29T11:00:00Z')]
    capture(path: 'teams/team/channels/channel/messages', body: { 'value' => roots })
    capture(path: 'teams/team/channels/channel/messages/root-one/replies', body: { 'value' => [source_message(id: 'reply')] })
    capture(path: 'teams/team/channels/channel/messages/root-two/replies', body: { 'value' => [source_message(id: 'reply')] })
    replies = messages(external_id: 'channel', limit: 2)[:messages]
    expect(replies.reject { |row| row[:context] }.map { |row| row[:reply_to_id] }).to contain_exactly('root-one', 'root-two')
    expect(replies.select { |row| row[:context] }.map { |row| row[:source_id] }).to contain_exactly('root-one', 'root-two')
    expect(messages(reader_key: 'unknown', external_id: 'channel')[:messages]).to eq([])
  end

  it 'does not bind an application subject to a human or reuse an expired token proof' do
    args = { reader_key: reader, tenant_id: tenant, subject_id: user_id, expires_at: Time.now + 3600 }
    expect(described_class.record_reader(**args, token_hash: 'a' * 64, subject_kind: 'user')).to include(success: true)
    expect(described_class.reader_context(token_hash: 'a' * 64)).to include(identity_id: 1, principal_id: 10)
    expect(described_class.record_reader(**args, token_hash: 'b' * 64, subject_kind: 'application')).to include(success: true)
    expect(described_class.reader_context(token_hash: 'b' * 64)).to include(identity_id: nil, principal_id: nil)
    @db[:teams_reader_contexts].where(token_hash: 'a' * 64).update(expires_at: Time.now - 1)
    expect(described_class.reader_context(token_hash: 'a' * 64)).to eq({})
  end

  it 'does not reuse a revoked readers account proof for a deferred projection' do
    args = { tenant_id: tenant, subject_id: user_id, subject_kind: 'user', expires_at: Time.now + 300 }
    described_class.record_reader(**args, reader_key: reader, token_hash: 'a' * 64)
    described_class.record_reader(**args, reader_key: 'other-reader', token_hash: 'b' * 64)
    expect(described_class.reader_context_by_key(reader_key: reader)).to include(principal_id: 10)

    described_class.invalidate_reader(reader_key: reader)

    expect(described_class.reader_context_by_key(reader_key: reader)).to eq({})
    expect(described_class.reader_context_by_key(reader_key: 'other-reader')).to include(reader_key: 'other-reader')
  end

  it 'rejects stale response snapshots without extending the current message observation' do
    now = Time.utc(2026, 10, 31).getlocal
    allow(Time).to receive(:now).and_return(now)
    path = 'chats/chat/messages/first'
    current = source_message(id: 'first', content: '<b>current</b>', modified: '2026-10-30T12:00:00Z')
    capture(path: path, body: current)
    allow(Time).to receive(:now).and_return(now + 299)

    rejected = capture(path: path, body: source_message(id: 'first', content: 'older'))

    expect(rejected).to include(success: false, error: 'stale_source_response')
    expect(described_class.read_response(request_url: "https://graph.microsoft.com/v1.0/#{path}", reader_key: reader)).to eq(hit: false)
    expect(described_class.source_message(reader_key: reader, source_path: path)).to include(
      success: true, message: include(body: '<b>current</b>', raw: current)
    )
    allow(Time).to receive(:now).and_return(now + 300)
    expect(described_class.source_message(reader_key: reader, source_path: path)).to include(success: false)
  end

  it 'invalidates older item and collection snapshots after a new edit or tombstone' do
    path = 'chats/chat/messages'
    first = source_message(id: 'first', content: 'old')
    capture(path: path, body: { 'value' => [first] })
    capture(path: "#{path}/first", body: first)
    capture(path: "#{path}/first", body: source_message(id: 'first', content: 'edited', modified: '2026-10-30T12:00:00Z'))
    expect(described_class.read_response(request_url: "https://graph.microsoft.com/v1.0/#{path}", reader_key: reader)).to eq(hit: false)

    capture(path: path, body: { 'value' => [{ 'id' => 'first', 'deletedDateTime' => '2026-10-30T13:00:00Z' }] })
    expect(described_class.read_response(request_url: "https://graph.microsoft.com/v1.0/#{path}/first", reader_key: reader)).to eq(hit: false)
    expect(capture(path: path, body: { 'value' => [first] })).to include(success: false, error: 'stale_source_response')
    expect(described_class.read_response(request_url: "https://graph.microsoft.com/v1.0/#{path}", reader_key: reader)).to eq(hit: false)
    expect(messages[:messages]).to eq([])
    expect(described_class.source_message(reader_key: reader, source_path: "#{path}/first")).to include(success: false)
  end

  it 'does not create source access from another reader stale representation' do
    path = 'chats/chat/messages/first'
    capture(path: path, body: source_message(id: 'first', content: 'current reader only', modified: '2026-10-30T12:00:00Z'))
    expect(capture(path: path, reader_key: 'other', body: source_message(id: 'first', content: 'obsolete')))
      .to include(success: false, error: 'stale_source_response')
    expect(described_class.source_message(reader_key: 'other', source_path: path)).to include(success: false)
    expect(described_class.read_response(request_url: "https://graph.microsoft.com/v1.0/#{path}", reader_key: 'other')).to eq(hit: false)
  end

  it 'binds exact source paths to the current reader body, sender and original payload' do
    path = 'teams/team/channels/channel/messages/root/replies/first'
    original = source_message(id: 'first', content: '<p>Reader-specific &amp; original</p>')
    capture(path: path, body: original)
    capture(path: path, reader_key: 'other', body: source_message(id: 'first', content: 'Other reader redaction'))

    result = described_class.source_message(reader_key: reader, source_path: "https://graph.microsoft.com/v1.0/#{path}")

    expect(result).to include(success: true, source_path: "/#{path}",
                              conversation: include(external_id: 'channel', kind: 'channel', source_kind: 'graph',
                                                    resource_path: '/teams/team/channels/channel'),
                              message: include(external_id: 'first', sender_external_id: user_id, sender_name: 'Jeff Smith',
                                               body: '<p>Reader-specific &amp; original</p>', body_type: 'html', raw: original))
    expect(Time.parse(result[:message][:source_created_at].to_s)).to eq(Time.iso8601(original['createdDateTime']))
    expect(described_class.source_message(reader_key: 'unknown', source_path: path)).to include(success: false)
    expect(described_class.source_message(reader_key: reader, source_path: path.sub('/root/', '/unseen/'))).to include(success: false)
    expect(described_class.source_message(reader_key: reader, source_path: path.sub('/first', ''))).to include(success: false)
    capture(path: path, body: source_message(id: 'first', content: 'new edit', modified: '2026-10-30T12:00:00Z'))
    expect(described_class.source_message(reader_key: reader, source_path: path)).to include(message: include(body: 'new edit'))
    expect(described_class.source_message(reader_key: 'other', source_path: path)).to include(success: false)
  end

  it 'keeps cached channel roots incomplete until every thread has fresh reply coverage' do
    path = 'teams/team/channels/channel/messages'
    roots = [source_message(id: 'root-one'), source_message(id: 'root-two')]
    capture(path: path, body: { 'value' => roots })

    expect(messages(external_id: 'channel')[:coverage]).to include(roots_complete: true, replies_complete: false, complete: false)
    capture(path: "#{path}/root-one/replies", body: { 'value' => [] })
    expect(messages(external_id: 'channel')[:coverage]).to include(complete: false)
    capture(path: "#{path}/root-two/replies", body: { 'value' => [source_message(id: 'new-reply', created: '2026-10-31T12:00:00Z')] })

    result = messages(external_id: 'channel')
    expect(result[:coverage]).to include(roots_complete: true, replies_complete: true, complete: true, stale: false)
    expect(result[:messages].last).to include(source_id: 'new-reply', reply_to_id: 'root-two')
    @db[:teams_sync_coverage].where(resource_path: "/#{path}/root-one/replies").update(expires_at: Time.now)
    expect(messages(external_id: 'channel')[:coverage]).to include(complete: false, stale: true)
  end

  it 'bounds replayed directory completeness by the original source and participant expiration' do
    now = Time.utc(2026, 10, 31).getlocal
    allow(Time).to receive(:now).and_return(now)
    paths = %w[me/chats chats/chat/members]
    capture(path: paths.first, body: { 'value' => [{ 'id' => 'chat', 'chatType' => 'oneOnOne' }] })
    capture(path: paths.last, body: { 'value' => [{ 'userId' => user_id, 'displayName' => 'Jeff Smith' }] })
    described_class.record_sync(reader_key: reader, resource_path: 'conversations/directory/chats', complete: true, resource_paths: paths)
    expect(described_class.find_people(reader_key: reader, query: 'Jeff Smith')).to include(complete: true)

    allow(Time).to receive(:now).and_return(now + 299)
    paths.each do |path|
      expect(described_class.read_response(reader_key: reader, request_url: "https://graph.microsoft.com/v1.0/#{path}")).to include(hit: true)
      described_class.record_sync(reader_key: reader, resource_path: path, complete: true)
    end
    described_class.record_sync(reader_key: reader, resource_path: 'conversations/directory/chats', complete: true, resource_paths: paths)
    allow(Time).to receive(:now).and_return(now + 300)

    expect(described_class.find_people(reader_key: reader, query: 'Jeff Smith')).to include(complete: false, people: [])
    expect(described_class.read_response(reader_key: reader, request_url: 'https://graph.microsoft.com/v1.0/me/chats')).to eq(hit: false)
  end

  it 'keeps continuation evidence within its current collection generation' do
    now = Time.now
    allow(Time).to receive(:now).and_return(now)
    path = '/chats/chat/members'
    next_url = "https://graph.microsoft.com/v1.0#{path}?$skiptoken=opaque"
    first = { 'value' => [{ 'userId' => user_id, 'displayName' => 'Jeff' }], '@odata.nextLink' => next_url }
    last = { 'value' => [{ 'userId' => 'other', 'displayName' => 'Other' }] }
    capture(path: 'chats/chat/members?$top=1', body: first)
    allow(Time).to receive(:now).and_return(now + 1)
    capture(path: 'chats/chat/members?$skiptoken=opaque', body: last)
    expect(described_class.source_response(reader_key: reader, source_path: path, body: first)).to include(success: true)
    expect(described_class.source_response(reader_key: reader, source_path: path, body: last)).to include(success: true)

    allow(Time).to receive(:now).and_return(now + 2)
    current = { 'value' => [{ 'userId' => user_id, 'displayName' => 'Updated Jeff' }], '@odata.nextLink' => next_url }
    capture(path: 'chats/chat/members?$top=50', body: current)
    expect(described_class.source_response(reader_key: reader, source_path: path, body: first)).to include(success: false)
    expect(described_class.source_response(reader_key: reader, source_path: path, body: last)).to include(success: false)

    allow(Time).to receive(:now).and_return(now + 3)
    capture(path: 'chats/chat/members?$skiptoken=opaque', body: last)
    expect(described_class.source_response(reader_key: reader, source_path: path, body: current)).to include(success: true)
    expect(described_class.source_response(reader_key: reader, source_path: path, body: last)).to include(success: true)
  end

  it 'does not certify absence when a participant expires before directory coverage' do
    paths = %w[me/chats chats/chat/members]
    capture(path: paths.first, body: { 'value' => [{ 'id' => 'chat', 'chatType' => 'oneOnOne' }] })
    capture(path: paths.last, body: { 'value' => [{ 'userId' => user_id, 'displayName' => 'Jeff Smith' }] })
    described_class.record_sync(reader_key: reader, resource_path: 'conversations/directory/chats', complete: true, resource_paths: paths)
    @db[:teams_source_participants].update(expires_at: Time.now)

    expect(described_class.find_people(reader_key: reader, query: 'Jeff Smith')).to include(complete: false, people: [])
  end
end
