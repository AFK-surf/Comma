defmodule BridgeForTeams.OrgSlugTest do
  use BridgeForTeams.DataCase, async: false

  alias BridgeForTeams.{OrgSlug, Orgs, TeamWorkspaceBridge}
  alias BridgeForTeams.Schema.Organization

  describe "slug format" do
    test "accepts 3 to 40 lowercase letters, digits and single inner hyphens" do
      for slug <- ["abc", "a1-b2", "team-42", String.duplicate("a", 40)] do
        assert OrgSlug.validate(slug) == :ok, slug
      end
    end

    test "rejects bad length, characters and hyphen placement" do
      for slug <- [
            "ab",
            String.duplicate("a", 41),
            "Acme",
            "ac_me",
            "ac me",
            "acmé",
            "-acme",
            "acme-",
            "ac--me",
            ""
          ] do
        assert OrgSlug.validate(slug) == {:error, :invalid_format}, slug
      end
    end

    test "rejects every reserved top-level path" do
      for slug <- OrgSlug.reserved(), byte_size(slug) >= 3 do
        assert OrgSlug.validate(slug) == {:error, :reserved}, slug
      end

      for slug <- ~w(pricing docs dashboard signup orgs api www self-host zh-tw) do
        assert slug in OrgSlug.reserved()
      end
    end

    test "slugify makes a valid slug within the length cap or gives up" do
      assert OrgSlug.slugify("  Acme Corp, Ltd.  ") == "acme-corp-ltd"
      assert OrgSlug.slugify("Pricing") == ""
      assert OrgSlug.slugify("龙") == ""
      assert OrgSlug.slugify(String.duplicate("ab ", 30), 31) |> byte_size() <= 31
      assert OrgSlug.validate(OrgSlug.slugify(String.duplicate("ab ", 30), 31)) == :ok
    end
  end

  describe "organization changeset" do
    test "normalizes the slug and trims the name of a new org" do
      assert {:ok, org} = Orgs.create_org(%{name: "  Acme  ", slug: " ACME-Slug "})
      assert org.name == "Acme"
      assert org.slug == "acme-slug"
    end

    test "rejects a new org with a bad or reserved slug" do
      assert {:error, cs} = Orgs.create_org(%{name: "Acme", slug: "ac--me"})
      assert {"has invalid format", _} = cs.errors[:slug]

      assert {:error, cs} = Orgs.create_org(%{name: "Acme", slug: "pricing"})
      assert {"is reserved", _} = cs.errors[:slug]
    end

    test "rejects names that are too short, too long, or carry control characters" do
      for name <- [
            "A",
            String.duplicate("a", 81),
            "Acme\nSupport",
            "Acme\u202Etroppus",
            "Ac\u200Bme"
          ] do
        assert {:error, cs} = Orgs.create_org(%{name: name, slug: "acme-name"}), inspect(name)
        assert cs.errors[:name], inspect(name)
      end

      assert {:ok, _org} = Orgs.create_org(%{name: "龙腾 科技", slug: "longteng"})
    end

    test "a legacy slug does not block other updates, but a slug change is checked" do
      {:ok, org} = Orgs.create_org(%{name: "Legacy", slug: "legacy-ok"})

      {1, _} =
        Repo.update_all(from(o in Organization, where: o.id == ^org.id),
          set: [slug: "Legacy_Slug", name: "L"]
        )

      legacy = Repo.get!(Organization, org.id)

      assert {:ok, renamed} = Orgs.update_org(legacy, %{"default_locale" => "en"})
      assert renamed.slug == "Legacy_Slug"

      assert {:ok, renamed} = Orgs.update_org(renamed, %{"name" => "Legacy Corp"})
      assert renamed.slug == "Legacy_Slug"

      assert {:error, cs} = Orgs.update_org(renamed, %{"slug" => "dashboard"})
      assert {"is reserved", _} = cs.errors[:slug]

      assert {:error, cs} = Orgs.update_org(renamed, %{"slug" => "bad slug"})
      assert {"has invalid format", _} = cs.errors[:slug]

      assert {:ok, %{slug: "legacy-new"}} = Orgs.update_org(renamed, %{"slug" => "Legacy-New"})
    end
  end

  describe "check_slug_availability/1" do
    test "reports format, reserved, taken, and available" do
      {:ok, _org} = Orgs.create_org(%{name: "Taken", slug: "taken-slug"})

      assert Orgs.check_slug_availability("x") == {:error, :invalid_format}
      assert Orgs.check_slug_availability("billing") == {:error, :reserved}
      assert Orgs.check_slug_availability("taken-slug") == {:error, :taken}
      assert Orgs.check_slug_availability("free-slug") == {:ok, :available}
    end
  end

  describe "TeamWorkspaceBridge.check_org_slug_availability/2" do
    test "normalizes the slug and rate-limits per Comma user" do
      {:ok, _org} = Orgs.create_org(%{name: "Taken", slug: "bridge-taken"})
      user = "usr_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

      assert {:ok, %{slug: "bridge-taken", available: false, reason: :taken}} =
               TeamWorkspaceBridge.check_org_slug_availability(user, " Bridge-Taken ")

      assert {:ok, %{slug: "bridge-free", available: true, reason: nil}} =
               TeamWorkspaceBridge.check_org_slug_availability(user, "bridge-free")

      results =
        for _ <- 1..40, do: TeamWorkspaceBridge.check_org_slug_availability(user, "bridge-free")

      assert {:error, :rate_limited} in results

      other = user <> "-other"

      assert {:ok, %{available: true}} =
               TeamWorkspaceBridge.check_org_slug_availability(other, "bridge-free")
    end
  end
end
