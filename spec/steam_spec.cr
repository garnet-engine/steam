require "spec"
require "../src/garnet-steam"

private class FakeSteamFlatApi < Garnet::Steam::FlatApi
  property? initialized = false
  property? shutdown_called = false
  property callbacks_pumped = 0
  property fake_steam_id = 76561198000000001_u64
  property fake_persona = "GarnetDev"
  property? deck = false
  getter achievements = {} of String => Bool
  getter progress = {} of String => Tuple(UInt32, UInt32)
  getter stats = {} of String => Int32
  getter files = {} of String => Bytes
  getter presence = {} of String => String
  getter installed_dlc = Set(UInt32).new

  def restart_app_if_necessary?(app_id : UInt32) : Bool
    app_id == 999_u32
  end

  def init : Bool
    @initialized = true
  end

  def shutdown : Nil
    @shutdown_called = true
  end

  def run_callbacks : Nil
    @callbacks_pumped += 1
  end

  def steam_id : UInt64
    @fake_steam_id
  end

  def persona_name : String
    @fake_persona
  end

  def unlock_achievement(name : String) : Bool
    @achievements[name] = true
    true
  end

  def achievement_unlocked?(name : String) : Bool?
    @achievements[name]?
  end

  def indicate_achievement_progress(name : String, current : UInt32, max : UInt32) : Bool
    @progress[name] = {current, max}
    true
  end

  def get_stat_int(name : String) : Int32?
    @stats[name]?
  end

  def set_stat_int(name : String, value : Int32) : Bool
    @stats[name] = value
    true
  end

  def store_stats : Bool
    true
  end

  def file_write(name : String, data : Bytes) : Bool
    @files[name] = data.dup
    true
  end

  def file_read(name : String) : Bytes?
    @files[name]?.try(&.dup)
  end

  def file_delete(name : String) : Bool
    !@files.delete(name).nil?
  end

  def file_list : Array(Tuple(String, Int32))
    @files.map { |name, bytes| {name, bytes.size} }
  end

  def set_rich_presence(key : String, value : String) : Bool
    @presence[key] = value
    true
  end

  def clear_rich_presence : Nil
    @presence.clear
  end

  def dlc_installed?(dlc_app_id : UInt32) : Bool
    @installed_dlc.includes?(dlc_app_id)
  end

  def steam_deck? : Bool
    @deck
  end

  def show_gamepad_text_input(prompt : String, initial : String, max_length : Int32, password : Bool) : Bool
    _ = {prompt, initial, max_length, password}
    true
  end

  def filter_text(text : String) : String
    text.gsub("bad", "***")
  end
end

describe "Garnet::Steam backend" do
  it "integrates with Garnet::Services::Client, manifest mapping, Steam Cloud, DLC, and Steam Deck" do
    api = FakeSteamFlatApi.new
    api.deck = true
    api.installed_dlc << 48001_u32

    manifest = Garnet::Services::ServiceManifest.new(
      achievements: {"first_win" => {"steam" => "ACH_FIRST_WIN"}},
      stats: {"wins" => {"steam" => "STAT_WINS"}},
      entitlements: {"soundtrack" => {"steam" => "48001"}}
    )

    backend = Garnet::Steam::Backend.new(api, app_id: 480_u32)
    client = Garnet::Services::Client.new(backend, manifest)

    backend.steam_id.should eq(76561198000000001_u64)
    backend.steam_deck?.should be_true
    client.primary_user.try(&.display_name).should eq("GarnetDev")

    client.set_achievement_progress("first_win", 40_f32).value!.should be_true
    api.progress["ACH_FIRST_WIN"].should eq({40_u32, 100_u32})
    client.unlock_achievement("first_win").value!.should be_true
    api.achievements["ACH_FIRST_WIN"].should be_true
    client.increment_stat("wins", 2).value!.should eq(2_i64)
    api.stats["STAT_WINS"].should eq(2)

    client.cloud_write("save0.dat", "steam-cloud-bytes".to_slice).completed?.should be_true
    String.new(client.cloud_read("save0.dat").value!).should eq("steam-cloud-bytes")
    client.cloud_list.value!.size.should eq(1)
    client.cloud_delete("save0.dat").value!.should be_true

    client.set_presence("#Status_Playing", {"level" => "3"})
    api.presence["steam_display"].should eq("#Status_Playing")
    api.presence["level"].should eq("3")
    client.clear_presence
    api.presence.should be_empty

    client.owns_entitlement?("soundtrack").should be_true
    backend.dlc_installed?(48001_u32).should be_true
    client.filter_text("bad word").should eq("*** word")

    client.tick(0.016_f32)
    api.callbacks_pumped.should eq(1)

    backend.notify_overlay(true)
    events = client.drain_events
    events.any?(Garnet::Services::OverlayToggled).should be_true
    events.any? { |event| event.is_a?(Garnet::Services::AchievementUnlocked) && event.id == "first_win" }.should be_true

    client.close
    api.shutdown_called?.should be_true
  end
end
