defmodule Vagus.App.Capabilities do
  @moduledoc """
  The capabilities an app container loses from Docker's default set.

  Upstream's `DockerApp.dropped_capabilities` (`supervisor/docker/app.py`),
  behind the same two feature flags (`Vagus.API.SupervisorOptions`):

    * `app_drop_net_raw` drops `NET_RAW`, which allows ARP and MAC spoofing
      on the network the apps share;
    * `app_reduced_capabilities` drops `AUDIT_WRITE`, `MKNOD` and `SETFCAP`.

  A capability the app asks for in `privileged:` is kept either way.
  """

  @net_raw ["NET_RAW"]
  @reduced ~w(AUDIT_WRITE MKNOD SETFCAP)

  @doc """
  The capabilities to drop for an app requesting `requested`, given the
  feature `flags` (flag name to boolean; a missing flag is off).
  """
  @spec dropped([String.t()], %{optional(String.t()) => boolean()}) :: [String.t()]
  def dropped(requested, flags) when is_list(requested) and is_map(flags) do
    candidates =
      if(flags["app_drop_net_raw"] == true, do: @net_raw, else: []) ++
        if(flags["app_reduced_capabilities"] == true, do: @reduced, else: [])

    candidates -- requested
  end
end
