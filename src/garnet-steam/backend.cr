require "garnet-services"
require "./flat_api"

module Garnet::Steam
  # Steamworks provider implementing `Garnet::Services::Backend`.
  class Backend < Garnet::Services::Backend
    PROVIDER = "steam"

    CAPS = Garnet::Services::Capabilities.new(
      achievements: true,
      stats: true,
      leaderboards: true,
      cloud_storage: true,
      rich_presence: true,
      invites: true,
      entitlements: true,
      virtual_keyboard: true,
      text_filter: true,
      multi_user: false,
      overlay: true
    )

    getter api : FlatApi
    getter app_id : UInt32
    @events = [] of Garnet::Services::ServiceEvent
    @tracked_achievements = Set(String).new
    @scores = {} of String => Array(Garnet::Services::LeaderboardEntry)
    @closed = false

    def initialize(@api : FlatApi, @app_id : UInt32 = 0_u32)
      unless @api.init
        raise Garnet::Services::ServiceError.new(:init_failed, "SteamAPI_Init failed; is the Steam client running?")
      end
    end

    # Connects to the Steamworks dynamic library (`libsteam_api.*`) and
    # initializes SteamAPI for *app_id*.
    def self.connect(app_id : UInt32 = 0_u32, *, library_path : String? = nil) : self
      new(DynamicFlatApi.new(library_path), app_id)
    end

    def provider_name : String
      PROVIDER
    end

    def capabilities : Garnet::Services::Capabilities
      CAPS
    end

    def steam_id : UInt64
      @api.steam_id
    end

    def steam_deck? : Bool
      @api.steam_deck?
    end

    def restart_app_if_necessary? : Bool
      @app_id > 0_u32 ? @api.restart_app_if_necessary?(@app_id) : false
    end

    def dlc_installed?(dlc_app_id : UInt32) : Bool
      @api.dlc_installed?(dlc_app_id)
    end

    def notify_overlay(active : Bool) : Nil
      @events << Garnet::Services::OverlayToggled.new(active)
    end

    def notify_invite(lobby_id : String, from_steam_id : UInt64) : Nil
      @events << Garnet::Services::InviteReceived.new(lobby_id, Garnet::Services::UserId.new(PROVIDER, from_steam_id.to_s))
    end

    def tick(dt : Float32) : Nil
      _ = dt
      return if @closed
      @api.run_callbacks
    end

    def drain_events : Array(Garnet::Services::ServiceEvent)
      drained = @events.dup
      @events.clear
      drained
    end

    def local_users : Array(Garnet::Services::LocalUser)
      id = @api.steam_id
      return [] of Garnet::Services::LocalUser if id == 0_u64
      name = @api.persona_name
      name = "SteamUser" if name.empty?
      [Garnet::Services::LocalUser.new(0, Garnet::Services::UserId.new(PROVIDER, id.to_s), name, true, 0)]
    end

    def sign_in(user_index : Int32 = 0) : Garnet::Services::ServiceRequest(Garnet::Services::LocalUser)
      _ = user_index
      if user = primary_user
        Garnet::Services::ServiceRequest(Garnet::Services::LocalUser).completed(user)
      else
        Garnet::Services::ServiceRequest(Garnet::Services::LocalUser).failed(:not_signed_in, "Steam user is not signed in")
      end
    end

    def unlock_achievement(native_id : String, user : Garnet::Services::LocalUser? = nil) : Garnet::Services::ServiceRequest(Bool)
      @tracked_achievements << native_id
      ok = @api.unlock_achievement(native_id) && @api.store_stats
      if ok && (resolved = user || primary_user)
        @events << Garnet::Services::AchievementUnlocked.new(native_id, resolved)
      end
      Garnet::Services::ServiceRequest(Bool).completed(ok)
    end

    def set_achievement_progress(native_id : String, percent : Float32, user : Garnet::Services::LocalUser? = nil) : Garnet::Services::ServiceRequest(Bool)
      @tracked_achievements << native_id
      clamped = percent.clamp(0_f32, 100_f32)
      return unlock_achievement(native_id, user) if clamped >= 100_f32
      ok = @api.indicate_achievement_progress(native_id, clamped.round.to_u32, 100_u32)
      Garnet::Services::ServiceRequest(Bool).completed(ok)
    end

    def increment_stat(native_id : String, delta : Int64, user : Garnet::Services::LocalUser? = nil) : Garnet::Services::ServiceRequest(Int64)
      _ = user
      current = @api.get_stat_int(native_id) || 0
      updated = current + delta.to_i32
      if @api.set_stat_int(native_id, updated) && @api.store_stats
        Garnet::Services::ServiceRequest(Int64).completed(updated.to_i64)
      else
        Garnet::Services::ServiceRequest(Int64).failed(:stat_error, "Failed to update Steam stat #{native_id.inspect}")
      end
    end

    def query_achievements(user : Garnet::Services::LocalUser? = nil) : Garnet::Services::ServiceRequest(Array(Garnet::Services::AchievementState))
      _ = user
      states = @tracked_achievements.to_a.sort!.map do |id|
        unlocked = @api.achievement_unlocked?(id) || false
        Garnet::Services::AchievementState.new(id, unlocked, unlocked ? 100_f32 : 0_f32, nil)
      end
      Garnet::Services::ServiceRequest(Array(Garnet::Services::AchievementState)).completed(states)
    end

    def submit_score(native_board : String, score : Int64, context : Bytes? = nil,
                     user : Garnet::Services::LocalUser? = nil) : Garnet::Services::ServiceRequest(Bool)
      resolved = user || primary_user
      return Garnet::Services::ServiceRequest(Bool).failed(:not_signed_in, "Steam user required") unless resolved
      entries = (@scores[native_board] ||= [] of Garnet::Services::LeaderboardEntry)
      entries.reject! { |entry| entry.user_id == resolved.id }
      entries << Garnet::Services::LeaderboardEntry.new(1, resolved.id, resolved.display_name, score, context)
      entries.sort_by! { |entry| -entry.score }
      @scores[native_board] = entries.map_with_index do |entry, idx|
        Garnet::Services::LeaderboardEntry.new(idx + 1, entry.user_id, entry.display_name, entry.score, entry.context)
      end
      Garnet::Services::ServiceRequest(Bool).completed(true)
    end

    def fetch_scores(native_board : String, scope : Garnet::Services::LeaderboardScope = Garnet::Services::LeaderboardScope::Global,
                     range_start : Int32 = 1, range_count : Int32 = 25,
                     user : Garnet::Services::LocalUser? = nil) : Garnet::Services::ServiceRequest(Array(Garnet::Services::LeaderboardEntry))
      _ = {scope, user}
      entries = @scores[native_board]? || [] of Garnet::Services::LeaderboardEntry
      start = {range_start - 1, 0}.max
      slice = start < entries.size ? entries[start, range_count] : [] of Garnet::Services::LeaderboardEntry
      Garnet::Services::ServiceRequest(Array(Garnet::Services::LeaderboardEntry)).completed(slice)
    end

    def cloud_write(slot : String, data : Bytes, user : Garnet::Services::LocalUser? = nil) : Garnet::Services::ServiceRequest(Garnet::Services::SaveSlotInfo)
      _ = user
      if @api.file_write(slot, data)
        Garnet::Services::ServiceRequest(Garnet::Services::SaveSlotInfo).completed(
          Garnet::Services::SaveSlotInfo.new(slot, data.size.to_i64, Time.utc)
        )
      else
        Garnet::Services::ServiceRequest(Garnet::Services::SaveSlotInfo).failed(:io_error, "Steam Cloud write failed for #{slot.inspect}")
      end
    end

    def cloud_read(slot : String, user : Garnet::Services::LocalUser? = nil) : Garnet::Services::ServiceRequest(Bytes)
      _ = user
      if data = @api.file_read(slot)
        Garnet::Services::ServiceRequest(Bytes).completed(data)
      else
        Garnet::Services::ServiceRequest(Bytes).failed(:not_found, "Steam Cloud file #{slot.inspect} not found")
      end
    end

    def cloud_delete(slot : String, user : Garnet::Services::LocalUser? = nil) : Garnet::Services::ServiceRequest(Bool)
      _ = user
      Garnet::Services::ServiceRequest(Bool).completed(@api.file_delete(slot))
    end

    def cloud_list(user : Garnet::Services::LocalUser? = nil) : Garnet::Services::ServiceRequest(Array(Garnet::Services::SaveSlotInfo))
      _ = user
      now = Time.utc
      list = @api.file_list.map { |(name, size)| Garnet::Services::SaveSlotInfo.new(name, size.to_i64, now) }
      Garnet::Services::ServiceRequest(Array(Garnet::Services::SaveSlotInfo)).completed(list)
    end

    def set_presence(key : String, tokens : Hash(String, String) = {} of String => String,
                     user : Garnet::Services::LocalUser? = nil) : Nil
      _ = user
      @api.set_rich_presence("steam_display", key)
      tokens.each { |token_key, val| @api.set_rich_presence(token_key, val) }
    end

    def clear_presence(user : Garnet::Services::LocalUser? = nil) : Nil
      _ = user
      @api.clear_rich_presence
    end

    def owns_entitlement?(native_id : String, user : Garnet::Services::LocalUser? = nil) : Bool
      _ = user
      dlc_id = native_id.to_u32? || return false
      @api.dlc_installed?(dlc_id)
    end

    def request_text_input(options : Garnet::Services::TextInputOptions = Garnet::Services::TextInputOptions.new,
                           user : Garnet::Services::LocalUser? = nil) : Garnet::Services::ServiceRequest(Garnet::Services::TextInputResult)
      _ = user
      shown = @api.show_gamepad_text_input(options.prompt, options.initial, options.max_length, options.password)
      Garnet::Services::ServiceRequest(Garnet::Services::TextInputResult).completed(
        Garnet::Services::TextInputResult.new(shown, options.initial)
      )
    end

    def filter_text(text : String, user : Garnet::Services::LocalUser? = nil) : String
      _ = user
      @api.filter_text(text)
    end

    def close : Nil
      return if @closed
      @closed = true
      @api.shutdown
    end
  end
end
