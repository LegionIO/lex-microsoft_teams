# frozen_string_literal: true

require 'legion/extensions/microsoft_teams/runners/channel_messages'

module Legion
  module Extensions
    module MicrosoftTeams
      module Actor
        class ChannelPoller < Legion::Extensions::Actors::Every
          include Legion::Extensions::MicrosoftTeams::Helpers::Client

          def initialize(**opts)
            return unless enabled?

            super
          end

          def runner_class    = self.class
          def runner_function = 'manual'
          def time            = settings.dig(:channel_poller, :interval)
          def delay           = 300
          def run_now?        = false
          def use_runner?     = false
          def check_subtask?  = false
          def generate_task?  = false

          def enabled?
            settings.dig(:channel_poller, :enabled)
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'ChannelPoller#enabled?')
            false
          end

          def manual
            log.info('ChannelPoller polling team channels')
            token = delegated_token
            unless token
              log.debug('No token available, skipping poll')
              return
            end

            teams = fetch_joined_teams(token: token)
            log.debug("ChannelPoller#manual found #{teams.length} joined team(s)")

            teams.first(max_teams).each do |team|
              poll_team(team: team, token: token)
            rescue StandardError => e
              handle_exception(e, level: :error, operation: 'ChannelPoller#manual',
                               team: team['displayName'])
            end
          rescue StandardError => e
            handle_exception(e, level: :error, operation: 'ChannelPoller#manual')
          end

          private

          def fetch_joined_teams(token:)
            log.debug('ChannelPoller#fetch_joined_teams')
            conn = graph_connection(token: token, refresh: true)
            response = conn.get('me/joinedTeams')
            response.body&.dig('value') || []
          rescue StandardError => e
            handle_exception(e, level: :error, operation: 'ChannelPoller#fetch_joined_teams')
            []
          end

          def poll_team(team:, token:)
            team_id   = team['id']
            team_name = team['displayName'] || team_id
            log.debug("ChannelPoller#poll_team team_id=#{team_id} team_name=#{team_name}")

            channels = fetch_channels(team_id: team_id, token: token)
            selected = select_channels(channels)

            selected.first(max_channels_per_team).each do |channel|
              poll_channel(team_id: team_id, team_name: team_name, channel: channel, token: token)
            rescue StandardError => e
              handle_exception(e, level: :error, operation: 'ChannelPoller#poll_team',
                               channel: channel['displayName'], team: team_name)
            end
          end

          def fetch_channels(team_id:, token:)
            log.debug("ChannelPoller#fetch_channels team_id=#{team_id}")
            conn = graph_connection(token: token, refresh: true)
            response = conn.get("teams/#{URI.encode_uri_component(team_id.to_s)}/channels")
            response.body&.dig('value') || []
          rescue StandardError => e
            handle_exception(e, level: :error, operation: 'ChannelPoller#fetch_channels', team_id: team_id)
            []
          end

          def select_channels(channels)
            return channels if settings.dig(:channel_poller, :all_channels) == true

            general = channels.select { |c| c['displayName'] == 'General' }
            general.any? ? general : channels
          end

          def poll_channel(team_id:, team_name:, channel:, token:)
            channel_id   = channel['id']
            channel_name = channel['displayName'] || channel_id
            log.debug("ChannelPoller#poll_channel team_id=#{team_id} channel_name=#{channel_name}")

            conn     = graph_connection(token: token, refresh: true)
            response = conn.get(
              "teams/#{URI.encode_uri_component(team_id.to_s)}/channels/#{URI.encode_uri_component(channel_id.to_s)}/messages",
              { '$top' => 10, '$orderby' => 'lastModifiedDateTime desc' }
            )
            messages = response.body&.dig('value') || []
            new_msgs = messages.reject { |msg| msg['deletedDateTime'] }
            return if new_msgs.empty?

            log.info("#{team_name} / #{channel_name}: #{new_msgs.length} new message(s)")
            new_msgs.each do |msg|
              log_message(team_name: team_name, channel_name: channel_name, msg: msg)
            end
            return unless channel_traces_enabled?

            result = Legion::Extensions::MicrosoftTeams::Runners::ChannelMessages.project_channel_messages(
              token: token, team_id: team_id, channel_id: channel_id, messages: new_msgs
            )
            log.warn("ChannelPoller projection incomplete: #{result}") unless result[:success]
          end

          def log_message(team_name:, channel_name:, msg:)
            sender  = msg.dig('from', 'user', 'displayName') || 'Unknown'
            content = (msg.dig('body', 'content') || '').gsub(/<[^>]+>/, '').strip
            snippet = content.length > 100 ? "#{content[0, 100]}..." : content
            log.info("  [#{team_name}] ##{channel_name} | #{sender}: #{snippet}")
          end

          def max_teams
            settings.dig(:channel_poller, :max_teams)
          end

          def max_channels_per_team
            settings.dig(:channel_poller, :max_channels_per_team)
          end

          def delegated_token
            Legion::Extensions::Identity::Entra::Helpers::TokenManager.load_token(:delegated)
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'ChannelPoller#delegated_token')
            nil
          end

          def channel_traces_enabled?
            settings.dig(:channel_poller, :store_traces) == true
          end
        end
      end
    end
  end
end
