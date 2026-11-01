# lex-microsoft_teams

Microsoft Teams integration for [LegionIO](https://github.com/LegionIO/LegionIO). Connects to Microsoft Teams via Graph API and Bot Framework for chat, channel, and bot communication.

## Installation

```bash
gem install lex-microsoft_teams
```

## Data-first retrieval

Legion::Data is required. The extension's migrations/models store complete source responses, normalized conversations and messages, participants, artifacts, transcript cues, reader observations, pagination coverage and durable projection claims. Raw source persistence happens before optional Memory/Apollo processing; identical message text is not an identity key.

Runners perform source operations and return Hashes. Actors schedule ingestion and publish persisted live events; helpers provide account lookup, cache access, prompts and session utilities. The shared Faraday read-store middleware gives existing Graph/Bot runners the same capture and read-through behavior.

With the Legion runtime and its Data connection initialized:

```ruby
client = Legion::Extensions::MicrosoftTeams::Client.new(token: delegated_access_token)
client.find_people(person: 'Travis')
client.get_recent_conversation(person: 'Travis', scope: 'direct', limit: 50)
client.get_recent_conversation(person: 'travis@example.com', scope: 'meeting', refresh: true)
```

The corresponding tools are `teams.find_people` and `teams.get_recent_conversation`. Scopes are `direct` (default), `group`, `meeting`, `channel` and `all`. Ambiguous names return candidates instead of choosing the first match. Results include source links, both speakers when available, parent/adjacent context, and explicit coverage. An incomplete scan is not reported as a definitive absence or latest conversation.

Meeting selection is explicitly based on the latest **chat message**, not inferred speech. Full transcripts and parsed VTT cues are returned separately as meeting context. Attendance does not prove that someone spoke, and unresolved speaker identities remain unresolved. Binary/DOCX content is retained without pretending it has parsed VTT coverage.

### Privacy and identity

- Reader scopes include the accepted credential's tenant, account, application and permissions. A newly presented token must succeed upstream before it can unlock stored data; JWT claims alone are not proof.
- Shared Entra identities use immutable tenant/object keys. Discovering Jeff through Bob's data creates/reuses Jeff's identity with no authentication timestamp and no access to Bob's corpus. Later verified Jeff authentication reuses that identity. Cross-account/provider linking must already be explicit.
- Source observations and responses expire for serving purposes; raw records remain durable. Cache contains source-row IDs, not private response bodies. Every read rechecks database state; Cache outages do not erase source data.
- A 401/403 invalidates reader access. Freshness is bounded by `authorization_ttl`; permission changes are observed when a source is refreshed, not through an invented real-time authorization guarantee.
- Bot replies require persisted live source evidence matching the queued sender, content and destination. Historical imports never trigger replies. Memory context for a direct reply must have current source-version tags for authorized ordinary messages in that same conversation; edited, redacted, unversioned or unrelated traces are excluded.
- Global Memory/Apollo projections require the matching authenticated process principal, including a fresh source recheck before publication. Source tags are lineage, not an access-control substitute.

### Settings and failure behavior

Settings live under `extensions.microsoft_teams`; all defaults are declared by `default_settings`.

|Setting|Default|Purpose|
|---|---:|---|
|`store.enabled`|`true`|Capture and serve durable sources|
|`store.response_ttl`|300|Response freshness, seconds|
|`store.members_ttl`|3600|Membership response freshness ceiling|
|`store.artifact_ttl`|3600|Artifact response freshness ceiling|
|`store.authorization_ttl`|300|Upper bound on source authorization/freshness|
|`store.cache_ttl`|60|Cached source-row ID lifetime|
|`store.max_pages`|100|Bound pagination; report incomplete beyond this|
|`store.page_size`|50|Graph page size|
|`store.conversation_limit`|50|Maximum conversations in a scan|
|`store.max_messages`|200|Maximum recent-message working set|
|`cache_ingest.reader_key`|`nil`|Required explicit account scope for local imports|
|`cache_ingest.tenant_id`|`nil`|Optional known tenant for local provenance|

Response TTLs are capped by `authorization_ttl`; cached pages cannot renew their original authorization or directory coverage. `refresh: true` on natural retrieval bypasses response snapshots. The obsolete `cache.graph_ttl` and `cache.members_ttl` settings are replaced by `store`.

Reads fail closed if source persistence is unavailable: ingestion cannot acknowledge the source or advance its projection. A successful upstream mutation remains successful even if local capture fails, with `source_persisted: false`; never resend it just to repair the database. Projection completion requires a downstream acknowledgment; failures and uncertain outcomes retain raw source data and consume their durable claim without automatic replay. An asynchronous Apollo acknowledgment means accepted publication, not completed downstream processing.

Local imports require an explicit account-scoped reader key and retain native IDs/provenance without guessing Graph equivalence. Raw import does not authenticate that reader: global projection also requires a current verified reader bound to the process principal. Local cache actors remain disabled. Graph ingestion is outbound polling; subscription registration does not provide an inbound webhook receiver.

Release these coordinated changes with `lex-identity-entra >= 0.7.0`, `legion-cache >= 1.4.2`, `legion-data >= 1.8.4`, and LegionIO 1.9.53's identity-binding and absorber-acknowledgment corrections. Publish the Entra dependency before this extension.

## Functions

### Auth
- `acquire_token` — OAuth2 client credentials token for Graph API
- `acquire_bot_token` — OAuth2 token for Bot Framework
- `authorize_url` — Build Authorization Code + PKCE authorize URL for delegated consent
- `exchange_code` — Exchange authorization code for delegated access/refresh tokens
- `refresh_delegated_token` — Refresh a delegated token using a refresh token
- `request_device_code` — Start Device Code flow (headless fallback)
- `poll_device_code` — Poll for Device Code completion (RFC 8628 compliant)

### Teams
- `list_joined_teams` — List teams the user has joined
- `get_team` — Get team details
- `list_team_members` — List members of a team

### Chats
- `list_chats` — List 1:1 and group chats
- `get_chat` — Get chat details
- `create_chat` — Create a new chat
- `list_chat_members` — List chat participants
- `add_chat_member` — Add a member to a chat

### Messages
- `list_chat_messages` — List messages in a chat
- `get_chat_message` — Get a specific message
- `send_chat_message` — Send a message to a chat
- `reply_to_chat_message` — Reply to a message
- `list_message_replies` — List replies to a message

### Channels
- `list_channels` — List channels in a team
- `get_channel` — Get channel details
- `create_channel` — Create a new channel
- `update_channel` — Update channel properties
- `delete_channel` — Delete a channel
- `list_channel_members` — List channel members

### Channel Messages
- `list_channel_messages` — List messages in a channel
- `get_channel_message` — Get a specific channel message
- `send_channel_message` — Send a message to a channel
- `reply_to_channel_message` — Reply to a channel message
- `list_channel_message_replies` — List replies to a channel message

### Meetings
- `list_meetings` — List online meetings for a user
- `get_meeting` — Get meeting details
- `create_meeting` — Create an online meeting
- `update_meeting` — Update meeting properties
- `delete_meeting` — Delete a meeting
- `get_meeting_by_join_url` — Find a meeting by its join URL
- `list_attendance_reports` — List attendance reports for a meeting
- `get_attendance_report` — Get a specific attendance report with attendee records

### Transcripts
- `list_transcripts` — List available transcripts for a meeting
- `get_transcript` — Get transcript metadata
- `get_transcript_content` — Get transcript content (VTT default, DOCX optional via `format:` param)

### Presence
- `get_presence` — Get the availability and activity status for a user

### Subscriptions (Change Notifications)
- `list_subscriptions` — List active subscriptions
- `get_subscription` — Get subscription details
- `create_subscription` — Create a change notification subscription
- `renew_subscription` — Extend subscription expiration
- `delete_subscription` — Delete a subscription
- `subscribe_to_chat_messages` — Subscribe to chat message events
- `subscribe_to_channel_messages` — Subscribe to channel message events

### Local Cache (Offline)
- `extract_local_messages` — Extract messages from the Teams 2.x LevelDB local storage without Graph API credentials
- `local_cache_available?` — Check whether the local Teams cache exists on disk
- `local_cache_stats` — Get message count and date range stats from the local cache without extracting

### Cache Ingest
- `ingest_cache` — Persist complete local Teams source messages before optional episodic projections; returns `result` with `stored`, `projected`, `skipped` and `latest_time`

### People
- `get_profile` — Get Graph API profile for a user (default: `/me`)
- `list_people` — List relevant people for a user via `/me/people`

### AI Insights
- `list_meeting_ai_insights` — List AI-generated insights for an online meeting
- `get_meeting_ai_insight` — Get a specific AI insight
- `list_meeting_recordings` — List recordings for an online meeting
- `get_meeting_recording` — Get a specific meeting recording
- `list_call_records` — List call records from Graph API
- `get_call_record` — Get a specific call record

### Ownership
- `sync_owners` — Sync team ownership data from Graph API (single team or all teams)
- `detect_orphans` — Detect teams with no current owners
- `get_team_owners` — Get owners for a specific team

### Adaptive Cards
- `build_card` — Build an Adaptive Card payload
- `text_block` — Create a TextBlock element
- `fact_set` — Create a FactSet element
- `action_open_url` — Create an OpenUrl action
- `action_submit` — Create a Submit action
- `message_attachment` — Wrap a card as a message attachment

### Loop Components
- `create_loop_file` — Create a new `.loop` file in a user's OneDrive; returns drive item metadata including `webUrl`
- `loop_attachment` — Build a `fluidEmbedCard` attachment array for embedding an existing Loop component URL in a Teams message
- `post_loop_to_chat` — Post a Loop component inline into a Teams chat thread
- `post_loop_to_channel` — Post a Loop component inline into a Teams channel thread

> **Note:** Creating a `.loop` file provisions the OneDrive item; the Fluid Framework collaborative session is initialized by Teams on first open. Programmatic write access to Loop page *content* is not yet available via Microsoft Graph.

### Bot Framework
- `send_activity` — Send an activity to a conversation
- `reply_to_activity` — Reply to an existing activity
- `send_text` — Send a simple text message via bot
- `send_card` — Send an Adaptive Card via bot
- `create_conversation` — Create a new bot conversation
- `get_conversation_members` — List conversation members

### AI Bot
- `handle_message` — Internal live-event response loop for verified, persisted direct-chat messages; Graph/Bot send operations remain available separately
- `observe_message` — Conversation observer that extracts tasks, context, and relationship data from subscribed human chats (disabled by default, compliance-gated)

**Actors:**
- `CacheBulkIngest` / `CacheSync` — Local LevelDB imports (disabled; manual imports require explicit account scope)
- `DirectChatPoller` — Every 30s when enabled; baselines history before publishing subsequent live messages
- `ObservedChatPoller` — Every 60s when enabled; subscribed conversations, separately compliance-gated
- `MessageProcessor` — AMQP subscription actor, routes messages by mode
- `AuthValidator` — Once at boot: validates and restores delegated tokens
- `TokenRefresher` — Every 15min: keeps delegated tokens fresh
- `ProfileIngest` — Once (5s delay): four-phase cognitive data pipeline after auth
- `ApiIngest` — Every 60min: durable Graph source ingestion before optional projections
- `ChannelPoller` — Every 120s when enabled: persists latest channel messages; optional source-gated traces. `all_channels` defaults to `false` (prefer General); `store_traces` defaults to `false`.
- `MeetingIngest` — Every 15min: meetings, transcripts and AI insights; revisits late artifacts
- `PresencePoller` — Every 300s when enabled: persists Graph presence before change processing
- `AbsorbMeeting` — Subscription: absorbs Teams meeting data via absorber framework
- `IncrementalSync` — Every 15min: periodic source refresh with durable version-aware projection claims

**Helpers:**
- `SessionManager` — Multi-turn LLM session lifecycle with lex-memory persistence
- `PromptResolver` — Settings/mode prompts, authenticated-owner preferences and authorized trace context; no inert per-conversation override layer
- `HighWaterMark` — Per-chat message deduplication via legion-cache
- `TokenCache` — In-memory OAuth token cache with pre-expiry refresh (app + delegated slots)
- `SubscriptionRegistry` — Conversation observation subscriptions (in-memory + lex-memory)
- `BrowserAuth` — Delegated OAuth orchestrator (PKCE, headless detection, browser launch)
- `CallbackServer` — Ephemeral TCP server for OAuth redirect callback
- `TraceRetriever` — Strength-ranked, source-authorized context restricted to the direct reply's conversation

### Delegated Authentication (v0.5.0)

Opt-in browser-based OAuth for delegated Microsoft Graph permissions (e.g., meeting transcripts).

**Authorization Code + PKCE** (primary): Opens the user's browser for Entra ID login, captures the callback on an ephemeral local port, exchanges the code with PKCE verification.

**Device Code** (fallback): Automatically selected in headless/SSH environments (no `DISPLAY`/`WAYLAND_DISPLAY`). Displays a URL and code for the user to enter on any device.

```ruby
# Via CLI
# legion auth teams --tenant-id TENANT --client-id CLIENT

# Via code
auth = Legion::Extensions::MicrosoftTeams::Helpers::BrowserAuth.new(
  tenant_id: 'your-tenant-id',
  client_id: 'your-client-id'
)
result = auth.authenticate  # returns token hash with access_token, refresh_token, expires_in
```

Tokens are stored in Vault at a per-user path (`{USER}/microsoft_teams/delegated_token`) and silently refreshed before expiry.

## Standalone Client

The `Client` includes the Graph/Bot runners, natural conversation retrieval, local imports, file/artifact APIs and ingestion operations. Initialize the Legion runtime's Data connection and extension migrations before using data-first retrieval.

```ruby
client = Legion::Extensions::MicrosoftTeams::Client.new(
  tenant_id:     'your-tenant-id',
  client_id:     'your-app-id',
  client_secret: 'your-client-secret'
)
client.authenticate!

# Graph API
client.list_chats
client.send_chat_message(chat_id: 'chat-id', content: 'Hello!')

# Bot Framework
client.send_text(
  service_url: 'https://smba.trafficmanager.net/teams/',
  conversation_id: 'conv-id',
  text: 'Hello from bot'
)

# Local cache extraction does not authenticate the local account.
client.local_cache_available?
client.extract_local_messages(since: Time.now - 86_400, reader_key: 'local-account-scope')
```

## Requirements

- Ruby >= 3.4
- [LegionIO](https://github.com/LegionIO/LegionIO) framework
- Microsoft Entra ID application with appropriate Graph API permissions

## License

MIT
