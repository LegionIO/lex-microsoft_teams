# frozen_string_literal: true

module Legion
  module Extensions
    module MicrosoftTeams
      module Data
        module Model
          class SourceMessage < Sequel::Model(Legion::Data::Connection.sequel[:teams_source_messages])
          end
        end
      end
    end
  end
end
