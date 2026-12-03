defmodule Vagus.Runtime.Engine.PodmanRenderTest do
  # Golden argv for every spec shape Vagus creates. Each list was also run
  # through `podman create` on podman 6.1.4 and accepted.
  use ExUnit.Case, async: true

  alias Vagus.Addon.Backend.Container, as: AppContainer
  alias Vagus.Addon.Backend.Spec
  alias Vagus.Core.Container, as: CoreContainer
  alias Vagus.Runtime.Engine.{ContainerSpec, Podman}
  alias Vagus.Runtime.ResolvConf

  @ip "172.30.32.2"
  @fixed ~w(--pull=never --pids-limit=-1 --ipc=private --unsetenv=container --http-proxy=false)
  @log %{dir: "/run/vagus/logs", max_bytes: 2_097_152}
  # The stub of the hassio DNS settings every container is created with.
  @stub "/run/vagus/podman/resolv/48123d1372ec047e.conf"

  # On tmpfs, capped at the frugal profile's 2 MiB, in the byte count podman
  # reads.
  defp log_opts(name) do
    ["--log-driver", "k8s-file", "--log-opt", "path=/run/vagus/logs/#{name}.log"] ++
      ["--log-opt", "max-size=2097152"]
  end

  test "Core" do
    spec =
      CoreContainer.to_container_spec("2026.7.0",
        token: "t",
        tz: "UTC",
        dbus?: true,
        homeassistant_path: "/root/vagus/core/config"
      )

    fingerprint = spec.labels[CoreContainer.spec_fingerprint_label()]

    assert Podman.render_create(spec, @log) ==
             ["create", "--name", "homeassistant"] ++
               @fixed ++
               log_opts("homeassistant") ++
               [
                 "--hostname",
                 "homeassistant",
                 "--env",
                 "SUPERVISOR=#{@ip}",
                 "--env",
                 "HASSIO=#{@ip}",
                 "--env",
                 "SUPERVISOR_TOKEN",
                 "--env",
                 "HASSIO_TOKEN",
                 "--env",
                 "SUPERVISOR_CORE_API_SOCKET=/run/supervisor/core.sock",
                 "--env",
                 "TZ=UTC",
                 "--label",
                 "io.vagus.spec-fingerprint=#{fingerprint}",
                 "--network",
                 "host",
                 "--add-host",
                 "supervisor:#{@ip}",
                 "--mount",
                 "type=bind,src=/dev,dst=/dev,ro=true",
                 "--mount",
                 "type=bind,src=/run/dbus,dst=/run/dbus,ro=true",
                 "--mount",
                 "type=bind,src=/run/udev,dst=/run/udev,ro=true",
                 "--mount",
                 "type=bind,src=/run/supervisor,dst=/run/supervisor",
                 "--mount",
                 "type=bind,src=/root/vagus/core/config,dst=/config",
                 "--mount",
                 "type=bind,src=#{@stub},dst=/etc/resolv.conf,ro=true",
                 "--tmpfs",
                 "/tmp:rw,noexec,nosuid,nodev,notmpcopyup",
                 "--privileged",
                 "--oom-score-adj",
                 "-300",
                 "--restart",
                 "unless-stopped",
                 "--",
                 "ghcr.io/home-assistant/home-assistant:2026.7.0"
               ]
  end

  defp app(overrides) do
    struct!(
      %Spec{
        name: "addon_local_x",
        image: "ghcr.io/vagus/aarch64-addon-x:1.2.0",
        env: %{"TZ" => "UTC", "SUPERVISOR_TOKEN" => "tok", "HASSIO_TOKEN" => "tok"},
        extra_hosts: %{"supervisor" => @ip, "hassio" => @ip},
        dns: ["172.30.32.3"],
        dns_search: ["local.hass.io"],
        dns_options: ["timeout:10"],
        tmpfs: %{"/dev/shm" => ""}
      },
      overrides
    )
  end

  test "a bridged app" do
    spec =
      app(
        hostname: "local-x",
        network: :hassio,
        init: true,
        cap_add: ["NET_ADMIN", "SYS_RAWIO"],
        apparmor: "addon_local_x",
        mounts: [
          %{source: "/data/addons/data/local_x", target: "/data"},
          %{source: "/data/share", target: "/share", read_only: true, propagation: "rslave"},
          %{source: "/dev", target: "/dev", read_only: true, read_only_non_recursive: true},
          %{source: "/run/dbus", target: "/run/dbus", read_only: true, system: true}
        ],
        device_cgroup_rules: ["c 189:* rwm"],
        ports: %{"8080/tcp" => 8080, "53/udp" => 5353, "9000/tcp" => nil},
        labels: %{"io.hass.version" => "1.2.0"}
      )

    assert Podman.render_create(AppContainer.to_container_spec(spec), @log) ==
             ["create", "--name", "addon_local_x"] ++
               @fixed ++
               log_opts("addon_local_x") ++
               [
                 "--hostname",
                 "local-x",
                 "--env",
                 "HASSIO_TOKEN",
                 "--env",
                 "SUPERVISOR_TOKEN",
                 "--env",
                 "TZ=UTC",
                 "--label",
                 "io.hass.version=1.2.0",
                 "--label",
                 "supervisor_managed=",
                 "--network",
                 "hassio",
                 "--network-alias",
                 "local-x",
                 "--dns",
                 "172.30.32.3",
                 "--dns-search",
                 "local.hass.io",
                 "--dns-option",
                 "timeout:10",
                 "--hosts-file=none",
                 "--add-host",
                 "hassio:#{@ip}",
                 "--add-host",
                 "supervisor:#{@ip}",
                 "--mount",
                 "type=bind,src=/data/addons/data/local_x,dst=/data",
                 "--mount",
                 "type=bind,src=/data/share,dst=/share,ro=true,bind-propagation=rslave",
                 "--mount",
                 "type=bind,src=/dev,dst=/dev,ro=true",
                 "--mount",
                 "type=bind,src=/run/dbus,dst=/run/dbus,ro=true",
                 "--tmpfs",
                 "/dev/shm:rw,noexec,nosuid,nodev,notmpcopyup",
                 "--device-cgroup-rule",
                 "c 189:* rwm",
                 "--cap-add",
                 "NET_ADMIN",
                 "--cap-add",
                 "SYS_RAWIO",
                 "--cap-add",
                 "AUDIT_WRITE",
                 "--cap-add",
                 "MKNOD",
                 "--cap-add",
                 "NET_RAW",
                 "--init",
                 "--oom-score-adj",
                 "200",
                 "--security-opt",
                 "seccomp=unconfined",
                 "--security-opt",
                 "apparmor=addon_local_x",
                 "--restart",
                 "no",
                 "--publish",
                 "5353:53/udp",
                 "--publish",
                 "8080:8080/tcp",
                 "--publish",
                 "9000/tcp",
                 "--",
                 "ghcr.io/vagus/aarch64-addon-x:1.2.0"
               ]
  end

  test "a host-network app" do
    spec =
      app(
        name: "addon_local_y",
        image: "ghcr.io/vagus/aarch64-addon-y:2.0.0",
        network: :host,
        init: true,
        ports: %{"8080/tcp" => 8080},
        pid_mode: "host",
        uts_mode: "host",
        cmd: ["/run.sh", "--flag"]
      )

    assert Podman.render_create(AppContainer.to_container_spec(spec), @log) ==
             ["create", "--name", "addon_local_y"] ++
               @fixed ++
               log_opts("addon_local_y") ++
               [
                 "--env",
                 "HASSIO_TOKEN",
                 "--env",
                 "SUPERVISOR_TOKEN",
                 "--env",
                 "TZ=UTC",
                 "--label",
                 "supervisor_managed=",
                 "--network",
                 "host",
                 "--add-host",
                 "hassio:#{@ip}",
                 "--add-host",
                 "supervisor:#{@ip}",
                 "--mount",
                 "type=bind,src=#{@stub},dst=/etc/resolv.conf,ro=true",
                 "--tmpfs",
                 "/dev/shm:rw,noexec,nosuid,nodev,notmpcopyup",
                 "--cap-add",
                 "AUDIT_WRITE",
                 "--cap-add",
                 "MKNOD",
                 "--cap-add",
                 "NET_RAW",
                 "--oom-score-adj",
                 "200",
                 "--security-opt",
                 "seccomp=unconfined",
                 "--restart",
                 "no",
                 "--pid",
                 "host",
                 "--uts",
                 "host",
                 "--",
                 "ghcr.io/vagus/aarch64-addon-y:2.0.0",
                 "/run.sh",
                 "--flag"
               ]
  end

  describe "devicetree" do
    import ExUnit.CaptureLog

    @describetag :tmp_dir

    setup %{tmp_dir: dir} do
      File.mkdir_p!(Path.join(dir, "devicetree/base"))
      %{fw: dir}
    end

    defp dt_spec(fields),
      do: struct!(%ContainerSpec{name: "n", image: "i", network: :host}, fields)

    defp render_dt(fields, fw, opts \\ []) do
      spec = dt_spec(fields)
      args = Podman.devicetree_args(spec, [firmware_dir: fw] ++ opts)
      Podman.render_create(spec, @log, "/run/resolv", args)
    end

    defp adjacent(argv, flag, value),
      do: Enum.any?(Enum.chunk_every(argv, 2, 1, :discard), &(&1 == [flag, value]))

    defp bound?(argv, fw),
      do:
        adjacent(argv, "--mount", "type=bind,src=#{fw}/devicetree/base,dst=/device-tree,ro=true")

    defp security_opts(argv),
      do: for({"--security-opt", v} <- Enum.zip(argv, tl(argv)), do: v)

    defp seed(fw, names), do: Enum.each(names, &File.mkdir_p!(Path.join(fw, &1)))

    test "unset renders exactly the golden argv, whatever the host has", %{fw: fw} do
      seed(fw, ~w(efi acpi dmi))

      golden =
        ["create", "--name", "n"] ++
          @fixed ++
          log_opts("n") ++
          [
            "--network",
            "host",
            "--mount",
            "type=bind,src=/run/resolv.conf,dst=/etc/resolv.conf,ro=true",
            "--cap-add",
            "AUDIT_WRITE",
            "--cap-add",
            "MKNOD",
            "--cap-add",
            "NET_RAW",
            "--security-opt",
            "seccomp=unconfined",
            "--",
            "i"
          ]

      for unset <- [[], [devicetree: nil], [devicetree: false]] do
        fields = [security_opt: ["seccomp=unconfined"]] ++ unset
        assert Podman.devicetree_args(dt_spec(fields), firmware_dir: fw) == {[], []}
        assert render_dt(fields, fw) == golden
      end
    end

    test "set binds the base read-only, unmasks /sys/firmware and re-masks the rest", %{fw: fw} do
      seed(fw, ~w(efi acpi dmi fdt))
      argv = render_dt([devicetree: true, security_opt: ["seccomp=unconfined"]], fw)

      assert bound?(argv, fw)

      assert security_opts(argv) == [
               "seccomp=unconfined",
               "unmask=/sys/firmware",
               "mask=/sys/firmware/acpi:/sys/firmware/dmi:/sys/firmware/efi:/sys/firmware/fdt"
             ]

      assert adjacent(argv, "--security-opt", "unmask=/sys/firmware")
    end

    test "devicetree itself is never masked", %{fw: fw} do
      seed(fw, ~w(efi))
      argv = render_dt([devicetree: true], fw)
      assert "mask=/sys/firmware/efi" in argv
      refute Enum.any?(argv, &(&1 =~ "mask=" and &1 =~ "devicetree"))
    end

    test "nothing else in /sys/firmware means unmask alone", %{fw: fw} do
      argv = render_dt([devicetree: true], fw)
      assert security_opts(argv) == ["unmask=/sys/firmware"]
    end

    test "a host without a device tree gets no mount and no unmask, and a warning", %{fw: fw} do
      File.rm_rf!(Path.join(fw, "devicetree"))
      seed(fw, ~w(efi))

      log =
        capture_log(fn ->
          assert Podman.devicetree_args(dt_spec(devicetree: true), firmware_dir: fw) == {[], []}
        end)

      assert log =~ "[warning]"
      assert log =~ "Vagus.Runtime.Engine.Podman: n asked for the device tree"
      assert length(String.split(log, "asked for the device tree")) == 2
    end

    test "a failed listing keeps /sys/firmware masked but still binds, and says why", %{fw: fw} do
      log =
        capture_log(fn ->
          argv = render_dt([devicetree: true], fw, ls: fn _ -> {:error, :eacces} end)
          assert bound?(argv, fw)
          assert security_opts(argv) == []
        end)

      assert log =~ "n keeps /sys/firmware masked"
      assert log =~ "could not be listed: :eacces"
    end

    test "an entry name that cannot sit in a mask= value keeps /sys/firmware masked", %{fw: fw} do
      for bad <- ["a:b", "a,b", "a b", "efi\n", "", "../x"] do
        log =
          capture_log(fn ->
            argv = render_dt([devicetree: true], fw, ls: fn _ -> {:ok, ["efi", bad]} end)
            assert bound?(argv, fw), "bind missing for #{inspect(bad)}"
            assert security_opts(argv) == [], "#{inspect(bad)} was let through"
          end)

        assert log =~ "cannot be masked safely: #{inspect(bad)}"
      end
    end

    test "the app backend's spec renders through the same path", %{fw: fw} do
      seed(fw, ~w(efi))
      spec = AppContainer.to_container_spec(%Spec{name: "n", image: "i", devicetree: true})

      argv =
        Podman.render_create(
          spec,
          @log,
          "/run/resolv",
          Podman.devicetree_args(spec, firmware_dir: fw)
        )

      assert bound?(argv, fw)
      assert adjacent(argv, "--security-opt", "unmask=/sys/firmware")
    end
  end

  describe "single fields" do
    defp render(fields) do
      Podman.render_create(
        struct!(%ContainerSpec{name: "n", image: "i", network: :host}, fields),
        @log
      )
    end

    test "the live resolv.conf goes only into a host-network container without its own" do
      bind = ["--mount", "type=bind,src=/run/resolv.conf,dst=/etc/resolv.conf,ro=true"]
      assert bind -- render([]) == []
      assert bind -- render(dns: []) == []

      bridged = render(network: {:bridge, "hassio"})
      refute Enum.any?(bridged, &(&1 =~ "resolv.conf"))

      own = %{type: :bind, source: "/data/resolv", target: "/etc/resolv.conf", read_only: true}
      assert Enum.count(render(mounts: [own]), &(&1 =~ "dst=/etc/resolv.conf")) == 1
      assert Enum.count(render(mounts: [own], dns: ["1.2.3.4"]), &(&1 =~ "resolv.conf")) == 1
    end

    test "a host-network container with DNS settings binds their stub, and only it" do
      argv = render(dns: ["172.30.32.3"], dns_search: ["local.hass.io"])

      stub =
        ResolvConf.stub_path("/run/vagus/podman/resolv", ["172.30.32.3"], ["local.hass.io"], nil)

      assert ["--mount", "type=bind,src=#{stub},dst=/etc/resolv.conf,ro=true"] -- argv == []
      assert Enum.count(argv, &(&1 =~ "resolv")) == 1

      other = render(dns: ["172.30.32.3"], dns_search: ["elsewhere"])
      refute Enum.any?(other, &(&1 =~ stub))
    end

    test "a static address follows the bridge it is on, and never the host network" do
      argv = render(network: {:bridge, "agentnet"}, ip: "172.30.40.2")

      assert ["--network", "agentnet", "--ip", "172.30.40.2"] in Enum.chunk_every(argv, 4, 1)

      refute "--ip" in render(ip: "172.30.40.2")
      refute "--ip" in render(network: {:bridge, "hassio"})
    end

    test "a secret's value never reaches the argv" do
      argv = render(env: [{"TOKEN", "s3cret"}, {"TZ", "UTC"}], secret_env: ["TOKEN"])
      assert ["--env", "TOKEN", "--env", "TZ=UTC"] -- argv == []
      refute Enum.any?(argv, &(&1 =~ "s3cret"))
    end

    test "read-only non-recursive is plain ro, never bind-nonrecursive" do
      argv =
        render(
          mounts: [
            %{
              type: :bind,
              source: "/dev",
              target: "/dev",
              read_only: true,
              read_only_non_recursive: true
            }
          ]
        )

      assert ["--mount", "type=bind,src=/dev,dst=/dev,ro=true"] -- argv == []
      refute Enum.any?(argv, &(&1 =~ "nonrecursive"))
    end

    test "a given tmpfs option replaces its Docker default" do
      assert ["--tmpfs", "/run:rw,nosuid,nodev,notmpcopyup,exec"] --
               render(tmpfs: %{"/run" => "exec"}) ==
               []
    end

    test "init is dropped in the host PID namespace, hostname in the host UTS namespace" do
      argv = render(init: true, pid_mode: "host", hostname: "h", uts_mode: "host")
      refute "--init" in argv
      refute "--hostname" in argv
    end

    test "a dropped capability Docker grants and podman does not is just not added" do
      argv = render(cap_drop: ["NET_RAW", "AUDIT_WRITE", "MKNOD"])
      refute "--cap-drop" in argv
      refute Enum.any?(["AUDIT_WRITE", "MKNOD", "NET_RAW"], &(&1 in argv))
    end

    test "a dropped capability podman grants by default is dropped" do
      argv = render(cap_drop: ["NET_RAW", "SETFCAP"])
      assert ["--cap-drop", "SETFCAP"] -- argv == []
      assert ["--cap-add", "AUDIT_WRITE", "--cap-add", "MKNOD"] -- argv == []
      refute "NET_RAW" in argv
    end

    test "a privileged container drops nothing" do
      refute "--cap-drop" in render(privileged: true, cap_drop: ["SETFCAP"])
    end

    test "a privileged container gets the spec's capabilities but not Docker's three" do
      argv = render(privileged: true, cap_add: ["NET_ADMIN"])
      assert ["--cap-add", "NET_ADMIN"] -- argv == []
      refute Enum.any?(["AUDIT_WRITE", "MKNOD", "NET_RAW"], &(&1 in argv))
    end

    test "DNS flags render on a bridge only: the host network binds its stub instead" do
      dns = [dns: ["172.30.32.3"], dns_search: ["local.hass.io"], dns_options: ["timeout:10"]]

      for flag <- ~w(--dns --dns-search --dns-option) do
        refute flag in render(dns)
        assert flag in render([network: {:bridge, "hassio"}] ++ dns)
      end
    end

    test "ports publish only from a bridge" do
      refute "--publish" in render(ports: %{"80/tcp" => 80})
      assert "--publish" in render(network: {:bridge, "hassio"}, ports: %{"80/tcp" => 80})
    end
  end

  test "the log path and cap come from the Host's log config" do
    argv =
      Podman.render_create(%ContainerSpec{name: "n", image: "i", network: :host}, %{
        dir: "/x",
        max_bytes: 8_388_608
      })

    assert ["--log-opt", "path=/x/n.log", "--log-opt", "max-size=8388608"] -- argv == []
  end

  test "the agentnet network is internal, its leases in the top half" do
    assert Podman.render_network(Vagus.Network.Agentnet.spec()) == [
             "network",
             "create",
             "--driver",
             "bridge",
             "--disable-dns",
             "--subnet",
             "172.30.40.0/24",
             "--gateway",
             "172.30.40.1",
             "--ip-range",
             "172.30.40.128-172.30.40.254",
             "--interface-name",
             "agentnet",
             "--internal",
             "--",
             "agentnet"
           ]
  end

  test "the hassio network" do
    assert Podman.render_network(Vagus.Network.spec()) == [
             "network",
             "create",
             "--driver",
             "bridge",
             "--disable-dns",
             "--subnet",
             "172.30.32.0/23",
             "--gateway",
             "172.30.32.1",
             "--ip-range",
             "172.30.33.0-172.30.33.255",
             "--interface-name",
             "hassio",
             "--",
             "hassio"
           ]
  end
end
