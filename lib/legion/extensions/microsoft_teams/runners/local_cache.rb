# frozen_string_literal: true

require 'legion/extensions/microsoft_teams/local_cache/extractor'

module Legion
  module Extensions
    module MicrosoftTeams
      module Runners
        module LocalCache
          extend Legion::Extensions::Definitions

          module_function

          definition :extract_local_messages, mcp_exposed: false
          definition :local_cache_available?, mcp_exposed: false
          definition :local_cache_stats, mcp_exposed: false

          # Extract messages from the local Teams LevelDB cache.
          # Works offline without Graph API credentials.
          def extract_local_messages(db_path: nil, since: nil, channels: nil, senders: nil, skip_bots: true, **)
            opts = {}
            opts[:db_path] = db_path if db_path
            extractor = MicrosoftTeams::LocalCache::Extractor.new(**opts)
            messages = extractor.extract(since: since, channels: channels,
                                         senders: senders, skip_bots: skip_bots)
            { result: messages.map(&:to_h), source_context: :unresolved_local_account }
          end

          # Check if the local Teams cache is available.
          def local_cache_available?(db_path: nil, **)
            opts = {}
            opts[:db_path] = db_path if db_path
            extractor = MicrosoftTeams::LocalCache::Extractor.new(**opts)
            { result: extractor.available? }
          end

          # Get stats about the local Teams cache without extracting messages.
          def local_cache_stats(db_path: nil, **)
            opts = {}
            opts[:db_path] = db_path if db_path
            extractor = MicrosoftTeams::LocalCache::Extractor.new(**opts)
            { result: extractor.stats }
          end

          include Legion::Extensions::Helpers::Lex if Legion::Extensions.const_defined?(:Helpers, false) &&
                                                      Legion::Extensions::Helpers.const_defined?(:Lex, false)
        end
      end
    end
  end
end
