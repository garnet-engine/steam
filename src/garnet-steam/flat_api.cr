module Garnet::Steam
  {% if flag?(:win32) %}
    private lib LibSteamLoader
      fun load_library = LoadLibraryA(name : LibC::Char*) : Void*
      fun get_proc = GetProcAddress(handle : Void*, name : LibC::Char*) : Void*
      fun free_library = FreeLibrary(handle : Void*) : Int32
    end
  {% else %}
    private lib LibSteamLoader
      RTLD_NOW = 2
      fun dlopen(filename : LibC::Char*, flags : LibC::Int) : Void*
      fun dlsym(handle : Void*, symbol : LibC::Char*) : Void*
      fun dlclose(handle : Void*) : LibC::Int
    end
  {% end %}

  # Low-level abstraction over Steamworks' flat C ABI (`steam_api_flat.h`).
  # Production uses `DynamicFlatApi`; tests inject an in-memory double.
  abstract class FlatApi
    abstract def restart_app_if_necessary?(app_id : UInt32) : Bool
    abstract def init : Bool
    abstract def shutdown : Nil
    abstract def run_callbacks : Nil

    abstract def steam_id : UInt64
    abstract def persona_name : String

    abstract def unlock_achievement(name : String) : Bool
    abstract def achievement_unlocked?(name : String) : Bool?
    abstract def indicate_achievement_progress(name : String, current : UInt32, max : UInt32) : Bool
    abstract def get_stat_int(name : String) : Int32?
    abstract def set_stat_int(name : String, value : Int32) : Bool
    abstract def store_stats : Bool

    abstract def file_write(name : String, data : Bytes) : Bool
    abstract def file_read(name : String) : Bytes?
    abstract def file_delete(name : String) : Bool
    abstract def file_list : Array(Tuple(String, Int32))

    abstract def set_rich_presence(key : String, value : String) : Bool
    abstract def clear_rich_presence : Nil
    abstract def dlc_installed?(dlc_app_id : UInt32) : Bool

    abstract def steam_deck? : Bool
    abstract def show_gamepad_text_input(prompt : String, initial : String, max_length : Int32, password : Bool) : Bool
    abstract def filter_text(text : String) : String
  end

  # Dynamically loads `libsteam_api.dylib` / `libsteam_api.so` / `steam_api64.dll`
  # at runtime and dispatches through Steamworks' flat C ABI without requiring
  # proprietary SDK headers or binaries at compile time.
  class DynamicFlatApi < FlatApi
    @handle : Void*
    @initialized = false

    private alias FnRestart = Proc(UInt32, Bool)
    private alias FnInit = Proc(Bool)
    private alias FnInitFlat = Proc(Pointer(UInt8), Int32)
    private alias FnVoid = Proc(Nil)
    private alias FnIface = Proc(Void*)
    private alias FnSteamId = Proc(Void*, UInt64)
    private alias FnPersona = Proc(Void*, Pointer(UInt8))
    private alias FnSetAch = Proc(Void*, Pointer(UInt8), Bool)
    private alias FnGetAch = Proc(Void*, Pointer(UInt8), Pointer(Bool), Bool)
    private alias FnIndProg = Proc(Void*, Pointer(UInt8), UInt32, UInt32, Bool)
    private alias FnGetStat = Proc(Void*, Pointer(UInt8), Pointer(Int32), Bool)
    private alias FnSetStat = Proc(Void*, Pointer(UInt8), Int32, Bool)
    private alias FnStoreStats = Proc(Void*, Bool)
    private alias FnFileWrite = Proc(Void*, Pointer(UInt8), Pointer(Void), Int32, Bool)
    private alias FnFileSize = Proc(Void*, Pointer(UInt8), Int32)
    private alias FnFileRead = Proc(Void*, Pointer(UInt8), Pointer(Void), Int32, Int32)
    private alias FnFileDelete = Proc(Void*, Pointer(UInt8), Bool)
    private alias FnFileCount = Proc(Void*, Int32)
    private alias FnFileNameSize = Proc(Void*, Int32, Pointer(Int32), Pointer(UInt8))
    private alias FnSetPresence = Proc(Void*, Pointer(UInt8), Pointer(UInt8), Bool)
    private alias FnClearPresence = Proc(Void*, Nil)
    private alias FnDlc = Proc(Void*, UInt32, Bool)
    private alias FnSteamDeck = Proc(Void*, Bool)
    private alias FnShowInput = Proc(Void*, Int32, Int32, Pointer(UInt8), UInt32, Pointer(UInt8), Bool)
    private alias FnFilterText = Proc(Void*, Int32, UInt64, Pointer(UInt8), Pointer(UInt8), UInt32, Int32)

    def self.default_library_names : Array(String)
      names = [] of String
      if env_lib = ENV["GARNET_STEAMWORKS_LIB"]?
        names << env_lib unless env_lib.empty?
      end
      {% if flag?(:darwin) %}
        names << "libsteam_api.dylib"
      {% elsif flag?(:win32) %}
        names << "steam_api64.dll" << "steam_api.dll"
      {% else %}
        names << "libsteam_api.so"
      {% end %}
      names
    end

    def initialize(library_path : String? = nil)
      candidates = library_path ? [library_path] : DynamicFlatApi.default_library_names
      loaded = Pointer(Void).null
      candidates.each do |path|
        loaded = open_library(path)
        break unless loaded.null?
      end
      if loaded.null?
        raise Garnet::Services::ServiceError.new(
          :library_missing,
          "Could not load Steamworks library (tried #{candidates.join(", ")}); set GARNET_STEAMWORKS_LIB"
        )
      end
      @handle = loaded
    end

    def restart_app_if_necessary?(app_id : UInt32) : Bool
      fn = sym?(FnRestart, "SteamAPI_RestartAppIfNecessary")
      fn ? fn.call(app_id) : false
    end

    def init : Bool
      if flat = sym?(FnInitFlat, "SteamAPI_InitFlat")
        err_buf = Bytes.new(1024)
        @initialized = flat.call(err_buf.to_unsafe) == 0
      elsif legacy = sym?(FnInit, "SteamAPI_Init")
        @initialized = legacy.call
      else
        @initialized = false
      end
      @initialized
    end

    def shutdown : Nil
      if @initialized
        sym?(FnVoid, "SteamAPI_Shutdown").try(&.call)
        @initialized = false
      end
      close_library(@handle) unless @handle.null?
      @handle = Pointer(Void).null
    end

    def run_callbacks : Nil
      sym?(FnVoid, "SteamAPI_RunCallbacks").try(&.call)
    end

    def steam_id : UInt64
      iface = steam_user
      return 0_u64 if iface.null?
      sym?(FnSteamId, "SteamAPI_ISteamUser_GetSteamID").try(&.call(iface)) || 0_u64
    end

    def persona_name : String
      iface = steam_friends
      return "" if iface.null?
      ptr = sym?(FnPersona, "SteamAPI_ISteamFriends_GetPersonaName").try(&.call(iface))
      ptr && !ptr.null? ? String.new(ptr) : ""
    end

    def unlock_achievement(name : String) : Bool
      iface = steam_user_stats
      return false if iface.null?
      sym?(FnSetAch, "SteamAPI_ISteamUserStats_SetAchievement").try(&.call(iface, name.to_unsafe)) || false
    end

    def achievement_unlocked?(name : String) : Bool?
      iface = steam_user_stats
      return if iface.null?
      achieved = false
      ok = sym?(FnGetAch, "SteamAPI_ISteamUserStats_GetAchievement").try(&.call(iface, name.to_unsafe, pointerof(achieved))) || false
      ok ? achieved : nil
    end

    def indicate_achievement_progress(name : String, current : UInt32, max : UInt32) : Bool
      iface = steam_user_stats
      return false if iface.null?
      sym?(FnIndProg, "SteamAPI_ISteamUserStats_IndicateAchievementProgress").try(&.call(iface, name.to_unsafe, current, max)) || false
    end

    def get_stat_int(name : String) : Int32?
      iface = steam_user_stats
      return if iface.null?
      val = 0
      ok = sym?(FnGetStat, "SteamAPI_ISteamUserStats_GetStatInt32").try(&.call(iface, name.to_unsafe, pointerof(val))) || false
      ok ? val : nil
    end

    def set_stat_int(name : String, value : Int32) : Bool
      iface = steam_user_stats
      return false if iface.null?
      sym?(FnSetStat, "SteamAPI_ISteamUserStats_SetStatInt32").try(&.call(iface, name.to_unsafe, value)) || false
    end

    def store_stats : Bool
      iface = steam_user_stats
      return false if iface.null?
      sym?(FnStoreStats, "SteamAPI_ISteamUserStats_StoreStats").try(&.call(iface)) || false
    end

    def file_write(name : String, data : Bytes) : Bool
      iface = steam_remote_storage
      return false if iface.null?
      sym?(FnFileWrite, "SteamAPI_ISteamRemoteStorage_FileWrite").try(&.call(iface, name.to_unsafe, data.to_unsafe.as(Void*), data.size)) || false
    end

    def file_read(name : String) : Bytes?
      iface = steam_remote_storage
      return if iface.null?
      size = sym?(FnFileSize, "SteamAPI_ISteamRemoteStorage_GetFileSize").try(&.call(iface, name.to_unsafe)) || 0
      return if size <= 0
      buf = Bytes.new(size)
      read_len = sym?(FnFileRead, "SteamAPI_ISteamRemoteStorage_FileRead").try(&.call(iface, name.to_unsafe, buf.to_unsafe.as(Void*), size)) || 0
      read_len > 0 ? buf[0, read_len] : nil
    end

    def file_delete(name : String) : Bool
      iface = steam_remote_storage
      return false if iface.null?
      sym?(FnFileDelete, "SteamAPI_ISteamRemoteStorage_FileDelete").try(&.call(iface, name.to_unsafe)) || false
    end

    def file_list : Array(Tuple(String, Int32))
      iface = steam_remote_storage
      return [] of Tuple(String, Int32) if iface.null?
      count = sym?(FnFileCount, "SteamAPI_ISteamRemoteStorage_GetFileCount").try(&.call(iface)) || 0
      fn = sym?(FnFileNameSize, "SteamAPI_ISteamRemoteStorage_GetFileNameAndSize") || return [] of Tuple(String, Int32)
      Array(Tuple(String, Int32)).new(count) do |idx|
        size = 0
        ptr = fn.call(iface, idx, pointerof(size))
        {ptr.null? ? "" : String.new(ptr), size}
      end
    end

    def set_rich_presence(key : String, value : String) : Bool
      iface = steam_friends
      return false if iface.null?
      sym?(FnSetPresence, "SteamAPI_ISteamFriends_SetRichPresence").try(&.call(iface, key.to_unsafe, value.to_unsafe)) || false
    end

    def clear_rich_presence : Nil
      iface = steam_friends
      return if iface.null?
      sym?(FnClearPresence, "SteamAPI_ISteamFriends_ClearRichPresence").try(&.call(iface))
    end

    def dlc_installed?(dlc_app_id : UInt32) : Bool
      iface = steam_apps
      return false if iface.null?
      sym?(FnDlc, "SteamAPI_ISteamApps_BIsDlcInstalled").try(&.call(iface, dlc_app_id)) || false
    end

    def steam_deck? : Bool
      iface = steam_utils
      return false if iface.null?
      sym?(FnSteamDeck, "SteamAPI_ISteamUtils_IsSteamRunningOnSteamDeck").try(&.call(iface)) || false
    end

    def show_gamepad_text_input(prompt : String, initial : String, max_length : Int32, password : Bool) : Bool
      iface = steam_utils
      return false if iface.null?
      mode = password ? 1 : 0
      sym?(FnShowInput, "SteamAPI_ISteamUtils_ShowGamepadTextInput").try(&.call(iface, mode, 0, prompt.to_unsafe, max_length.to_u32, initial.to_unsafe)) || false
    end

    def filter_text(text : String) : String
      iface = steam_utils
      return text if iface.null?
      fn = sym?(FnFilterText, "SteamAPI_ISteamUtils_FilterText") || return text
      out_buf = Bytes.new(text.bytesize + 64)
      written = fn.call(iface, 0, 0_u64, text.to_unsafe, out_buf.to_unsafe, out_buf.size.to_u32)
      written > 0 ? String.new(out_buf.to_unsafe) : text
    end

    private def steam_user : Void*
      first_iface("SteamAPI_SteamUser_v023", "SteamAPI_SteamUser_v021", "SteamAPI_SteamUser_v020")
    end

    private def steam_user_stats : Void*
      first_iface("SteamAPI_SteamUserStats_v013", "SteamAPI_SteamUserStats_v012", "SteamAPI_SteamUserStats_v011")
    end

    private def steam_remote_storage : Void*
      first_iface("SteamAPI_SteamRemoteStorage_v016", "SteamAPI_SteamRemoteStorage_v014")
    end

    private def steam_friends : Void*
      first_iface("SteamAPI_SteamFriends_v017", "SteamAPI_SteamFriends_v015")
    end

    private def steam_apps : Void*
      first_iface("SteamAPI_SteamApps_v008")
    end

    private def steam_utils : Void*
      first_iface("SteamAPI_SteamUtils_v010", "SteamAPI_SteamUtils_v009")
    end

    private def first_iface(*names : String) : Void*
      names.each do |name|
        if fn = sym?(FnIface, name)
          ptr = fn.call
          return ptr unless ptr.null?
        end
      end
      Pointer(Void).null
    end

    private def sym?(type : T.class, name : String) : T? forall T
      return if @handle.null?
      ptr = load_symbol(@handle, name)
      return if ptr.null?
      T.new(ptr, Pointer(Void).null)
    end

    private def open_library(path : String) : Void*
      {% if flag?(:win32) %}
        LibSteamLoader.load_library(path.to_unsafe)
      {% else %}
        LibSteamLoader.dlopen(path.to_unsafe, LibSteamLoader::RTLD_NOW)
      {% end %}
    end

    private def load_symbol(handle : Void*, name : String) : Void*
      {% if flag?(:win32) %}
        LibSteamLoader.get_proc(handle, name.to_unsafe)
      {% else %}
        LibSteamLoader.dlsym(handle, name.to_unsafe)
      {% end %}
    end

    private def close_library(handle : Void*) : Nil
      {% if flag?(:win32) %}
        LibSteamLoader.free_library(handle)
      {% else %}
        LibSteamLoader.dlclose(handle)
      {% end %}
    end
  end
end
