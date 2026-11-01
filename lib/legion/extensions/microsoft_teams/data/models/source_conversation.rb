# frozen_string_literal: true

module Legion
  module Extensions
    module MicrosoftTeams
      module Data
        module Model
          class SourceConversation < Sequel::Model(Legion::Data::Connection.sequel[:teams_source_conversations])
          end
        end
      end
    end
  end
end
