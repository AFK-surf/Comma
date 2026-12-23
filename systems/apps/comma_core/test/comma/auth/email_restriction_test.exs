defmodule Comma.Auth.EmailRestrictionTest do
  use ExUnit.Case, async: true

  alias Comma.Auth.EmailRestriction
  alias Comma.TestSupport.MxRecords

  defmodule Failing do
    def lookup(_name, _class, _type, _opts), do: raise("resolver down")
  end

  test "a domain whose mail goes through Cloudflare Email Routing is restricted" do
    MxRecords.put(%{
      "catchall.test" => ["route1.mx.cloudflare.net.", "route2.MX.cloudflare.net"],
      "mixed.test" => ["mx.mixed.test", "route3.mx.cloudflare.net"],
      "mail.test" => ["mx1.mail.test"]
    })

    assert EmailRestriction.restricted?("someone@CatchAll.test")
    assert EmailRestriction.cloudflare_routed?("someone@catchall.test")
    assert EmailRestriction.restricted?("someone@mixed.test")
    refute EmailRestriction.restricted?("someone@mail.test")
    refute EmailRestriction.restricted?("someone@no-mx.test")
    refute EmailRestriction.restricted?("not-an-email")
  end

  test "a domain routed through a shared disposable-email MX is restricted" do
    MxRecords.put(%{
      "rotating-burner.test" => ["mx.smtp.is."],
      "mailcom-alias.test" => ["mx00.mail.com"],
      "guerrilla-alias.test" => ["mail.guerrillamail.com"],
      "onesec-alias.test" => ["mx.1secmail.com"],
      "mailnesia-alias.test" => ["mailnesia.com"],
      "tempmail-alias.test" => ["mail.wabblywabble.com", "mail.wallywatts.com"],
      "tmailor-alias.test" => ["smtp.oneb.net"],
      "regular-provider.test" => ["aspmx.l.google.com", "mxa.mailgun.org"]
    })

    for domain <- [
          "rotating-burner.test",
          "mailcom-alias.test",
          "guerrilla-alias.test",
          "onesec-alias.test",
          "mailnesia-alias.test",
          "tempmail-alias.test",
          "tmailor-alias.test"
        ] do
      assert EmailRestriction.restricted?("someone@" <> domain)
      assert EmailRestriction.restricted_mx?("someone@" <> domain)
      refute EmailRestriction.cloudflare_routed?("someone@" <> domain)
    end

    refute EmailRestriction.restricted?("someone@regular-provider.test")
    refute EmailRestriction.restricted_mx?("someone@regular-provider.test")
  end

  test "a domain whose self-named MX resolves to a disposable-email server IP is restricted" do
    MxRecords.put(%{
      "self-mx-burner.test" => ["mail.self-mx-burner.test."],
      "clean-self-mx.test" => ["mail.clean-self-mx.test."]
    })

    MxRecords.put_a(%{
      "mail.self-mx-burner.test" => [{138, 197, 231, 202}],
      "mail.clean-self-mx.test" => [{93, 184, 216, 34}]
    })

    assert EmailRestriction.restricted?("someone@self-mx-burner.test")
    assert EmailRestriction.restricted_mx?("someone@self-mx-burner.test")
    refute EmailRestriction.restricted?("someone@clean-self-mx.test")
  end

  test "a domain with a disposable-email TXT/SPF fingerprint is restricted" do
    MxRecords.put(%{})

    MxRecords.put_txt(%{
      "dummy-spf-v4.test" => ["v=spf1 ip4:1.1.1.1 -all"],
      "dummy-spf-ula.test" => ["v=spf1 ip6:fd36:7c64:44d0::/48 -all"],
      "tmailor-token.test" => [
        "google-site-verification=XwxtFQRjlzZPYG9xK9AhMY1zdi2c24Zy20JumeRESdg"
      ],
      "normal-spf.test" => ["v=spf1 include:_spf.google.com ip6:2001:4860:4000::/36 ~all"]
    })

    for domain <- ["dummy-spf-v4.test", "dummy-spf-ula.test", "tmailor-token.test"] do
      assert EmailRestriction.restricted?("someone@" <> domain)
    end

    refute EmailRestriction.restricted?("someone@normal-spf.test")
  end

  test "a listed domain is restricted without a lookup" do
    SystemsRuntime.Test.put_env(:comma_core, :mx_resolver, Failing)

    assert EmailRestriction.listed?("someone@0r9.org")
    assert EmailRestriction.listed?("someone@euploading.com")
    assert EmailRestriction.listed?("someone@quickinbox.net")
    assert EmailRestriction.listed?("someone@newmailzone.com")
    assert EmailRestriction.listed?("someone@celebgp.com")
    assert EmailRestriction.listed?("someone@tinpho.com")
    assert EmailRestriction.listed?("someone@konceptuel.com")
    assert EmailRestriction.listed?("someone@miaak.com")
    assert EmailRestriction.listed?("someone@new-sub.fr.nf")
    assert EmailRestriction.listed?("someone@new-sub.infos.st")
    assert EmailRestriction.listed?("someone@new-sub.biz.st")
    assert EmailRestriction.restricted?("someone@outlook.com")
    assert EmailRestriction.restricted?("someone@sub.mozmail.com")
  end

  test "a lookup that fails restricts nobody" do
    SystemsRuntime.Test.put_env(:comma_core, :mx_resolver, Failing)

    refute EmailRestriction.restricted?("someone@mail.test")
  end
end
