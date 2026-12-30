defmodule CommaWeb.TestSupport.ColabOAuth do
  @moduledoc false

  @client_id "test-colab-client-id"
  @colab_scope "https://www.googleapis.com/auth/colaboratory"

  def configure_colab_oauth(plug) do
    SystemsRuntime.put_env(:salix_agent, :colab_oauth,
      client_id: @client_id,
      client_secret: "test-secret",
      redirect_uri: "https://sdk.cloud.google.com/applicationdefaultauthcode.html",
      auth_uri: "https://accounts.google.com/o/oauth2/auth",
      token_uri: "https://oauth2.googleapis.com/token",
      userinfo_uri: "https://www.googleapis.com/oauth2/v2/userinfo",
      colab_base_url: "https://colab.research.google.com",
      req_options: [plug: plug]
    )
  end

  def default_plug(opts) do
    sub = Keyword.get(opts, :sub, "sub-1001")
    email = Keyword.get(opts, :email, "gpu@gmail.com")
    balance = Keyword.get(opts, :balance, 2400.0)

    scope =
      Keyword.get(
        opts,
        :scope,
        "openid https://www.googleapis.com/auth/userinfo.email #{@colab_scope}"
      )

    fn conn ->
      now = SystemsClock.system_time(:second)

      case conn.request_path do
        "/token" ->
          header =
            Base.url_encode64(Jason.encode!(%{"alg" => "RS256", "typ" => "JWT"}), padding: false)

          payload =
            Base.url_encode64(
              Jason.encode!(%{
                "iss" => "https://accounts.google.com",
                "aud" => @client_id,
                "sub" => sub,
                "email" => email,
                "exp" => now + 3600
              }),
              padding: false
            )

          Plug.Conn.send_resp(
            conn |> Plug.Conn.put_resp_content_type("application/json"),
            200,
            Jason.encode!(%{
              "access_token" => "ya29.#{sub}",
              "refresh_token" => "1//refresh-#{sub}",
              "expires_in" => 3600,
              "token_type" => "Bearer",
              "scope" => scope,
              "id_token" => "#{header}.#{payload}.sig"
            })
          )

        "/tun/m/ccu-info" ->
          Plug.Conn.send_resp(
            conn |> Plug.Conn.put_resp_content_type("application/json"),
            200,
            ")]}\'\n" <>
              Jason.encode!(%{
                "currentBalance" => balance,
                "consumptionRateHourly" => 1.96,
                "eligibleGpus" => ["T4", "L4", "G4"]
              })
          )

        _ ->
          Plug.Conn.send_resp(conn, 404, "not found")
      end
    end
  end

  def cleanup_colab_tables(tenant_id, group_id) do
    for table <- [
          "colab_vm_leases",
          "colab_accounts",
          "colab_group_install_states",
          "colab_oauth_attempts"
        ] do
      _ = SalixStore.Repo.query("DELETE FROM #{table} WHERE tenant_id = $1", [tenant_id])
    end

    _ =
      SalixStore.Repo.query(
        "DELETE FROM colab_retired_scopes WHERE scope_key IN ($1, $2)",
        ["tenant:" <> tenant_id, "group:" <> group_id]
      )
  end
end
