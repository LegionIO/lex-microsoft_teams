# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'legion/extensions/microsoft_teams/local_cache/extractor'

RSpec.describe Legion::Extensions::MicrosoftTeams::LocalCache::Extractor do
  def encoded_record(fields)
    fields.to_a.flatten(1).map do |value|
      if [true, false].include?(value)
        value ? 'T' : 'F'
      else
        bytes = value.to_s.b
        [0x22, bytes.bytesize].pack('CC') + bytes
      end
    end.join
  end

  def message_record(id:, content: 'same words', edited: nil, deleted: false)
    fields = { 'clientmessageid' => "client-#{id}", 'content' => content,
               'composetime' => '2026-10-01T12:00:00Z', 'fromUserId' => '8:orgid:user-a',
               'parentMessageId' => 'parent-a', 'id' => id }
    prefix = encoded_record('id' => 'chat-a', 'threadType' => 'chat', 'lastMessage' => '')
    fields['edittime'] = edited if edited
    fields['isdeleted'] = deleted
    prefix + encoded_record(fields)
  end

  def extract_records(records)
    Dir.mktmpdir do |directory|
      File.write(File.join(directory, '0001.ldb'), '')
      reader = instance_double(Legion::Extensions::MicrosoftTeams::LocalCache::SSTableReader)
      allow(Legion::Extensions::MicrosoftTeams::LocalCache::SSTableReader).to receive(:new).and_return(reader)
      allow(reader).to receive(:each_entry) do |&block|
        records.each_with_index { |record, index| block.call("key-#{index}" + [((index + 1) << 8) | 1].pack('Q<'), record) }
      end
      described_class.new(db_path: directory).extract(skip_bots: false)
    end
  end

  it 'retains different source messages even when their text is identical' do
    messages = extract_records([message_record(id: 'one'), message_record(id: 'two')])

    expect(messages.map(&:message_id)).to contain_exactly('one', 'two')
    expect(messages.map(&:content)).to eq(['same words', 'same words'])
  end

  it 'keeps the newer edit and thread provenance when old snapshots overlap' do
    messages = extract_records([
                                 message_record(id: 'one', content: 'edited words', edited: '2026-10-02T12:00:00Z'),
                                 message_record(id: 'one', content: 'original words')
                               ])

    expect(messages.map(&:content)).to eq(['edited words'])
    expect(messages.first.parent_message_id).to eq('parent-a')
    expect(Base64.strict_decode64(messages.first.raw_source[:leveldb_record_base64])).to eq(
      message_record(id: 'one', content: 'edited words', edited: '2026-10-02T12:00:00Z')
    )
  end

  it 'retains a tombstone without requiring message text' do
    messages = extract_records([message_record(id: 'one', content: '', deleted: true)])

    expect(messages.first.message_id).to eq('one')
    expect(messages.first.deleted).to be(true)
  end
end
