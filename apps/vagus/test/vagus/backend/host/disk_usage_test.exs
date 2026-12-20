defmodule Vagus.Backend.Host.DiskUsageTest do
  use ExUnit.Case, async: true

  alias Vagus.Backend.Host.DiskUsage

  # A captured, realistic `df -k` two-line output fixture (filesystem name
  # deliberately long, like an overlay/tmpfs mount, to exercise the
  # whitespace-column split rather than a fixed-width parse).
  @df_output """
  Filesystem     1K-blocks     Used Available Use% Mounted on
  /dev/mmcblk0p4  33554432 23068672  10485760  69% /data
  """

  describe "parse/1" do
    test "converts KB columns to GB floats as {free, total, used}" do
      assert DiskUsage.parse(@df_output) == {10.0, 32.0, 22.0}
    end

    test "falls back to {0.0, 0.0, 0.0} on unparseable output" do
      assert DiskUsage.parse("not df output at all\n") == {0.0, 0.0, 0.0}
    end

    test "falls back to {0.0, 0.0, 0.0} on empty output" do
      assert DiskUsage.parse("") == {0.0, 0.0, 0.0}
    end
  end

  describe "usage_gb/1" do
    test "returns floats for a real, existing path (the test working directory)" do
      {free, total, used} = DiskUsage.usage_gb(".")

      assert is_float(free)
      assert is_float(total)
      assert is_float(used)
      assert total >= 0.0
    end

    test "falls back to {0.0, 0.0, 0.0} for a path df can't stat" do
      assert DiskUsage.usage_gb("/definitely/not/a/real/path/xyz") == {0.0, 0.0, 0.0}
    end
  end

  describe "a df that never returns" do
    import ExUnit.CaptureLog

    defp hung_df do
      test = self()

      fn _path ->
        send(test, {:df, self()})
        Process.sleep(:infinity)
      end
    end

    # The point is that the caller is released, so the fake never returns and
    # a missing bound shows as this timeout. The deadline is long enough for
    # the fake to have started before it fires.
    @describetag timeout: 10_000
    @deadline_ms 500

    test "usage_gb/2 answers the failure value at the deadline, and the run is killed" do
      opts = [df: hung_df(), timeout_ms: @deadline_ms]

      log = capture_log(fn -> assert DiskUsage.usage_gb("/data", opts) == {0.0, 0.0, 0.0} end)

      assert log =~ "df /data did not return"
      assert_received {:df, runner}
      refute Process.alive?(runner)
    end

    test "usage_bytes/2 does the same" do
      opts = [df: hung_df(), timeout_ms: @deadline_ms]

      capture_log(fn -> assert DiskUsage.usage_bytes("/data", opts) == {0, 0} end)

      assert_received {:df, runner}
      refute Process.alive?(runner)
    end

    test "read_bytes/2 says the read timed out, where usage_bytes/2 says nothing is free" do
      opts = [df: hung_df(), timeout_ms: @deadline_ms]

      capture_log(fn -> assert DiskUsage.read_bytes("/data", opts) == {:error, :timeout} end)
    end
  end

  describe "read_bytes/2" do
    test "a df that failed is still a reading of nothing, as in usage_bytes/2" do
      assert DiskUsage.read_bytes("/data", df: fn _path -> {"df: no such file", 1} end) ==
               {:ok, {0, 0}}
    end

    test "a df that answered is its parsed reading" do
      output = "Filesystem 1K-blocks Used Available Use% Mounted on\n/dev/x 1000 400 600 40% /\n"

      assert DiskUsage.read_bytes("/data", df: fn _path -> {output, 0} end) ==
               {:ok, {1_024_000, 614_400}}
    end
  end

  describe "parse_bytes/1" do
    test "parses the two-line df -k form into {total_bytes, free_bytes}" do
      output = """
      Filesystem     1K-blocks    Used Available Use% Mounted on
      /dev/mmcblk0p3  28893840 7548120  19873456  28% /root
      """

      assert DiskUsage.parse_bytes(output) ==
               {28_893_840 * 1024, 19_873_456 * 1024}
    end

    test "falls back to {0, 0} on malformed output" do
      assert DiskUsage.parse_bytes("") == {0, 0}
      assert DiskUsage.parse_bytes("just one line") == {0, 0}
      assert DiskUsage.parse_bytes("header\n/dev/x not numbers here\n") == {0, 0}
      assert DiskUsage.parse_bytes("header\ntoo few\n") == {0, 0}
    end
  end

  describe "usage_bytes/1" do
    test "returns non-negative integers for a real path" do
      {total, free} = DiskUsage.usage_bytes(".")

      assert is_integer(total) and total > 0
      assert is_integer(free) and free >= 0
      assert free <= total
    end

    test "falls back to {0, 0} for a path df can't stat" do
      assert DiskUsage.usage_bytes("/definitely/not/a/real/path/xyz") == {0, 0}
    end
  end

  describe "read_free_inodes/2" do
    test "reads the free column of df -P -i, GNU or busybox" do
      gnu =
        "Filesystem Inodes IUsed IFree IUse% Mounted on\n/dev/sda1 655360 1200 654160 1% /data\n"

      busybox =
        "Filesystem Inodes Used Available Use% Mounted on\n/dev/root 1000 10 990 1% /data\n"

      assert DiskUsage.read_free_inodes("/data", df: fn _ -> {gnu, 0} end) == {:ok, 654_160}
      assert DiskUsage.read_free_inodes("/data", df: fn _ -> {busybox, 0} end) == {:ok, 990}
    end

    test "a filesystem that reports no inodes has no inode limit" do
      overlay = "Filesystem Inodes IUsed IFree IUse% Mounted on\noverlay 0 0 0 - /\n"
      assert DiskUsage.read_free_inodes("/", df: fn _ -> {overlay, 0} end) == {:ok, :unlimited}
    end

    test "a failed or unparseable df is an error, not zero free" do
      assert DiskUsage.read_free_inodes("/x", df: fn _ -> {"df: /x: No such file", 1} end) ==
               {:error, :df_failed}

      assert DiskUsage.read_free_inodes("/x", df: fn _ -> {"garbage", 0} end) ==
               {:error, :df_failed}
    end

    test "reads a real path" do
      assert {:ok, free} = DiskUsage.read_free_inodes(".")
      assert free == :unlimited or (is_integer(free) and free >= 0)
    end
  end
end
