# SPDX-FileCopyrightText: 2024 ash_ai contributors <https://github.com/ash-project/ash_ai/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshAi.Mcp.ProtocolVersionTest do
  @moduledoc """
  Tests for the MCP protocol-version statement and the negotiation /
  downgrade behaviour introduced by the 2025-11-25 spec bump.

  Substantive assertions:

    * `initialize` advertises `"2025-11-25"` by default
    * Older clients (`"2024-11-05"`, `"2025-03-26"`) trigger a clean downgrade
      (server echoes the client's requested version)
    * Operator-supplied `:protocol_version_statement` still wins as the
      ceiling — clients can downgrade below it but not above
    * `MCP-Protocol-Version` request header is echoed on responses
    * `mcp-protocol-version` response header is set on the InitializeResult
      with the negotiated value
    * Capability map for the in-tree default still includes `tools`
  """

  # No RepoCase: the protocol-version negotiation logic is pure JSON-RPC
  # plumbing and does not touch the database. Keeping this test repo-free
  # also lets it run on substrates where the test Postgres role isn't
  # provisioned.
  use ExUnit.Case, async: true
  import Plug.{Conn, Test}

  alias AshAi.Mcp.Router
  alias AshAi.Mcp.Server

  @opts [tools: [:list_artists], otp_app: :ash_ai]

  describe "default protocol version" do
    test "initialize advertises 2025-11-25 when no client version sent" do
      response = initialize(@opts, params: %{"client" => %{"name" => "t", "version" => "1"}})

      assert response.status == 200
      body = Jason.decode!(response.resp_body)
      assert body["result"]["protocolVersion"] == "2025-11-25"
    end

    test "initialize sets the mcp-protocol-version response header" do
      response = initialize(@opts, params: %{"client" => %{"name" => "t", "version" => "1"}})

      [version | _] = Plug.Conn.get_resp_header(response, "mcp-protocol-version")
      assert version == "2025-11-25"
    end

    test "Server.latest_protocol_version/0 reports the constant" do
      assert Server.latest_protocol_version() == "2025-11-25"
    end

    test "Server.supported_protocol_versions/0 lists newest first" do
      assert ["2025-11-25" | _] = Server.supported_protocol_versions()
      assert "2025-03-26" in Server.supported_protocol_versions()
      assert "2024-11-05" in Server.supported_protocol_versions()
    end
  end

  describe "downgrade negotiation" do
    test "honours a 2024-11-05 client request and serves the older version" do
      response =
        initialize(@opts,
          params: %{
            "protocolVersion" => "2024-11-05",
            "client" => %{"name" => "legacy", "version" => "1"}
          }
        )

      body = Jason.decode!(response.resp_body)
      assert body["result"]["protocolVersion"] == "2024-11-05"

      [version | _] = Plug.Conn.get_resp_header(response, "mcp-protocol-version")
      assert version == "2024-11-05"
    end

    test "honours a 2025-03-26 client request" do
      response =
        initialize(@opts,
          params: %{
            "protocolVersion" => "2025-03-26",
            "client" => %{"name" => "midcycle", "version" => "1"}
          }
        )

      body = Jason.decode!(response.resp_body)
      assert body["result"]["protocolVersion"] == "2025-03-26"
    end

    test "falls back to server preferred when client requests an unknown version" do
      response =
        initialize(@opts,
          params: %{
            "protocolVersion" => "1999-01-01",
            "client" => %{"name" => "fictional", "version" => "1"}
          }
        )

      body = Jason.decode!(response.resp_body)
      # Server falls back to its own ceiling (the latest) so the client can
      # decide whether to disconnect or proceed.
      assert body["result"]["protocolVersion"] == "2025-11-25"
    end

    test "ignores a client version that is newer than the server ceiling" do
      response =
        initialize(@opts,
          params: %{
            "protocolVersion" => "2099-01-01",
            "client" => %{"name" => "future", "version" => "1"}
          }
        )

      body = Jason.decode!(response.resp_body)
      assert body["result"]["protocolVersion"] == "2025-11-25"
    end

    test "operator-pinned ceiling clamps the negotiated value" do
      pinned_opts = Keyword.put(@opts, :protocol_version_statement, "2025-03-26")

      # Client requests the latest; server is pinned to 2025-03-26, so we
      # advertise the pin (the ceiling).
      response =
        initialize(pinned_opts,
          params: %{
            "protocolVersion" => "2025-11-25",
            "client" => %{"name" => "future", "version" => "1"}
          }
        )

      body = Jason.decode!(response.resp_body)
      assert body["result"]["protocolVersion"] == "2025-03-26"
    end

    test "operator-pinned ceiling still allows clients to downgrade" do
      pinned_opts = Keyword.put(@opts, :protocol_version_statement, "2025-03-26")

      response =
        initialize(pinned_opts,
          params: %{
            "protocolVersion" => "2024-11-05",
            "client" => %{"name" => "legacy", "version" => "1"}
          }
        )

      body = Jason.decode!(response.resp_body)
      assert body["result"]["protocolVersion"] == "2024-11-05"
    end
  end

  describe "MCP-Protocol-Version request header" do
    test "is echoed on regular JSON responses when present" do
      session_id = initialize_session(@opts)

      response =
        conn(:post, "/", %{"method" => "tools/list", "id" => "list_1"})
        |> put_req_header("mcp-session-id", session_id)
        |> put_req_header("mcp-protocol-version", "2025-11-25")
        |> Router.call(@opts)

      assert response.status == 200
      [version | _] = Plug.Conn.get_resp_header(response, "mcp-protocol-version")
      assert version == "2025-11-25"
    end

    test "is omitted on regular JSON responses when client did not send it" do
      session_id = initialize_session(@opts)

      response =
        conn(:post, "/", %{"method" => "tools/list", "id" => "list_1"})
        |> put_req_header("mcp-session-id", session_id)
        |> Router.call(@opts)

      assert response.status == 200
      assert Plug.Conn.get_resp_header(response, "mcp-protocol-version") == []
    end
  end

  describe "capability advertisement" do
    test "tools capability is advertised in the InitializeResult" do
      response = initialize(@opts, params: %{"client" => %{"name" => "t", "version" => "1"}})
      body = Jason.decode!(response.resp_body)

      assert %{"tools" => %{"listChanged" => false}} = body["result"]["capabilities"]
    end

    test "serverInfo carries name and version" do
      response = initialize(@opts, params: %{"client" => %{"name" => "t", "version" => "1"}})
      body = Jason.decode!(response.resp_body)

      assert body["result"]["serverInfo"]["name"] == "MCP Server"
      assert is_binary(body["result"]["serverInfo"]["version"])
    end
  end

  # ----------------------------------------------------------------------------
  # Helpers
  # ----------------------------------------------------------------------------

  defp initialize(opts, params: params) do
    conn(:post, "/", %{
      "method" => "initialize",
      "id" => "init_1",
      "params" => params
    })
    |> Router.call(opts)
  end

  defp initialize_session(opts) do
    response = initialize(opts, params: %{"client" => %{"name" => "t", "version" => "1"}})
    [session_id | _] = Plug.Conn.get_resp_header(response, "mcp-session-id")
    session_id
  end
end
