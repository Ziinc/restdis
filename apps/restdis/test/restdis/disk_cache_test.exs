defmodule Restdis.Cache.DiskCacheTest do
  use ExUnit.Case, async: false

  alias Restdis.Cache.DiskCache
  alias Restdis.Cache.InstanceConfig
  alias Restdis.Cache.Key
  alias Restdis.Cache.TenantRegistry
  alias Restdis.Cache.TenantSupervisor

  setup do
    tenant_id = "dc_#{System.unique_integer([:positive])}"
    TenantSupervisor.ensure_started(Restdis.Cache, tenant_id)
    on_exit(fn -> Restdis.Cache.flush_tenant(tenant_id) end)
    {:ok, tenant_id: tenant_id}
  end

  test "put and get returns value", %{tenant_id: tenant_id} do
    key = Key.build(:table, "products", %{})
    value = [%{"id" => 1}, %{"id" => 2}]

    DiskCache.put(tenant_id, key, value, name: Restdis.Cache)
    assert {:ok, ^value} = DiskCache.get(Restdis.Cache, tenant_id, key)
  end

  test "get returns miss for unknown key", %{tenant_id: tenant_id} do
    key = Key.build(:table, "missing", %{})
    assert :miss = DiskCache.get(Restdis.Cache, tenant_id, key)
  end

  test "delete removes value", %{tenant_id: tenant_id} do
    key = Key.build(:table, "products", %{})
    DiskCache.put(tenant_id, key, "val", name: Restdis.Cache)
    DiskCache.delete(Restdis.Cache, tenant_id, key)
    assert :miss = DiskCache.get(Restdis.Cache, tenant_id, key)
  end

  test "stores and retrieves complex Elixir terms", %{tenant_id: tenant_id} do
    key = Key.build(:rpc, "my_fn", %{"arg" => "x"})
    value = %{nested: [1, 2, %{deep: true}], atom_key: :ok}

    DiskCache.put(tenant_id, key, value, name: Restdis.Cache)
    assert {:ok, ^value} = DiskCache.get(Restdis.Cache, tenant_id, key)
  end

  describe "disk_hash_bits" do
    setup do
      previous = InstanceConfig.get(Restdis.Cache, :disk_hash_bits)
      on_exit(fn -> InstanceConfig.put_field(Restdis.Cache, :disk_hash_bits, previous) end)
    end

    test "defaults to nil, so FeoxDB sizes its index itself" do
      assert InstanceConfig.get(Restdis.Cache, :disk_hash_bits) == nil
      refute Keyword.has_key?(DiskCache.store_opts(Restdis.Cache, "/tmp/s.feox"), :hash_bits)
    end

    test "start_link/1 keeps disk_hash_bits for the instance" do
      :ok = InstanceConfig.put(:hash_bits_instance, disk_hash_bits: 12)
      assert InstanceConfig.get(:hash_bits_instance, :disk_hash_bits) == 12
    end

    test "opens the tenant's FeoxDB store with hash_bits" do
      InstanceConfig.put_field(Restdis.Cache, :disk_hash_bits, 12)
      assert DiskCache.store_opts(Restdis.Cache, "/tmp/s.feox")[:hash_bits] == 12
    end

    test "a store opened with a tiny index still holds more entries than its buckets" do
      InstanceConfig.put_field(Restdis.Cache, :disk_hash_bits, 2)
      tenant_id = "dc_small_index_#{System.unique_integer([:positive])}"
      TenantSupervisor.ensure_started(Restdis.Cache, tenant_id)
      on_exit(fn -> Restdis.Cache.flush_tenant(tenant_id) end)

      keys = for i <- 1..200, do: Key.build(:table, "t#{i}", %{})

      for {key, i} <- Enum.with_index(keys),
          do: DiskCache.put(tenant_id, key, i, name: Restdis.Cache)

      for {key, i} <- Enum.with_index(keys),
          do: assert({:ok, ^i} = DiskCache.get(Restdis.Cache, tenant_id, key))
    end
  end

  test "persisted_entries/1 returns [] when the disk cache is not running" do
    tenant_id = "dc_never_started_#{System.unique_integer([:positive])}"
    assert DiskCache.persisted_entries(Restdis.Cache, tenant_id) == []
  end

  test "persisted_entries/1 returns only entries flagged persist: true", %{
    tenant_id: tenant_id
  } do
    persisted_key = Key.build(:table, "persisted", %{})
    plain_key = Key.build(:table, "plain", %{})

    DiskCache.put(tenant_id, persisted_key, "persisted-value", persist: true, name: Restdis.Cache)
    DiskCache.put(tenant_id, plain_key, "plain-value", name: Restdis.Cache)

    assert [{^persisted_key, "persisted-value"}] =
             DiskCache.persisted_entries(Restdis.Cache, tenant_id)
  end

  test "set_persist/3 returns :not_found for a missing key", %{tenant_id: tenant_id} do
    key = Key.build(:table, "missing", %{})
    assert :not_found = DiskCache.set_persist(Restdis.Cache, tenant_id, key, true)
  end

  test "get_with_ttl returns the remaining ttl for a ttl-bearing entry", %{tenant_id: tenant_id} do
    key = Key.build(:table, "products", %{})
    value = [%{"id" => 1}]

    DiskCache.put(tenant_id, key, value, ttl_ms: 60_000, name: Restdis.Cache)

    assert {:ok, ^value, ttl_ms} = DiskCache.get_with_ttl(Restdis.Cache, tenant_id, key)
    assert is_integer(ttl_ms)
    assert ttl_ms > 0 and ttl_ms <= 60_000
  end

  test "get_with_ttl returns nil ttl for an entry stored without ttl_ms", %{
    tenant_id: tenant_id
  } do
    key = Key.build(:table, "products", %{})
    DiskCache.put(tenant_id, key, "val", name: Restdis.Cache)

    assert {:ok, "val", nil} = DiskCache.get_with_ttl(Restdis.Cache, tenant_id, key)
  end

  test "get treats an expired ttl_ms entry as a miss and removes it", %{tenant_id: tenant_id} do
    key = Key.build(:table, "products", %{})
    DiskCache.put(tenant_id, key, "val", ttl_ms: -1, name: Restdis.Cache)

    assert :miss = DiskCache.get(Restdis.Cache, tenant_id, key)
    assert :miss = DiskCache.get_with_ttl(Restdis.Cache, tenant_id, key)
  end

  test "over-cap put with nothing evictable keeps every persisted entry", %{
    tenant_id: tenant_id
  } do
    key1 = Key.build(:table, "cap1", %{})
    key2 = Key.build(:table, "cap2", %{})
    value = String.duplicate("z", 500)

    DiskCache.put(tenant_id, key1, value, persist: true, name: Restdis.Cache)
    size_after_one = DiskCache.disk_size_bytes(Restdis.Cache, tenant_id)

    previous = InstanceConfig.get(Restdis.Cache, :disk_cap_bytes)
    InstanceConfig.put_field(Restdis.Cache, :disk_cap_bytes, size_after_one)

    on_exit(fn ->
      InstanceConfig.put_field(Restdis.Cache, :disk_cap_bytes, previous)
    end)

    DiskCache.put(tenant_id, key2, value, persist: true, name: Restdis.Cache)

    assert {:ok, ^value} = DiskCache.get(Restdis.Cache, tenant_id, key1)
    assert {:ok, ^value} = DiskCache.get(Restdis.Cache, tenant_id, key2)
  end

  test "values over FeoxDB's 4 MB record limit round-trip and survive a restart", %{
    tenant_id: tenant_id
  } do
    key = Key.build(:table, "big", %{})
    value = :crypto.strong_rand_bytes(9 * 1024 * 1024)

    assert :ok = DiskCache.put(tenant_id, key, value, persist: true, name: Restdis.Cache)
    assert {:ok, ^value} = DiskCache.get(Restdis.Cache, tenant_id, key)

    pid = TenantRegistry.whereis(Restdis.Cache, tenant_id, :tenant)
    Supervisor.stop(pid, :normal)
    TenantSupervisor.ensure_started(Restdis.Cache, tenant_id)

    assert {:ok, ^value} = DiskCache.get(Restdis.Cache, tenant_id, key)
    assert [{^key, ^value}] = DiskCache.persisted_entries(Restdis.Cache, tenant_id)
    assert 1 = DiskCache.count(Restdis.Cache, tenant_id)
  end

  test "flush removes every entry", %{tenant_id: tenant_id} do
    for i <- 1..3 do
      DiskCache.put(tenant_id, Key.build(:table, "f#{i}", %{}), i, name: Restdis.Cache)
    end

    assert :ok = DiskCache.flush(Restdis.Cache, tenant_id)
    assert 0 = DiskCache.count(Restdis.Cache, tenant_id)
    assert 0 = DiskCache.disk_size_bytes(Restdis.Cache, tenant_id)
    assert :miss = DiskCache.get(Restdis.Cache, tenant_id, Key.build(:table, "f1", %{}))
  end

  test "reverse_index_entries returns the recorded rows and list flag of live entries only", %{
    tenant_id: tenant_id
  } do
    row_key = Key.build(:table, "widgets", %{"id" => "eq.1"})
    list_key = Key.build(:table, "widgets", %{})
    expired_key = Key.build(:table, "widgets", %{"id" => "eq.2"})

    DiskCache.put(tenant_id, row_key, %{"id" => 1},
      name: Restdis.Cache,
      reverse_index: %{rows: [{"widgets", 1}], list?: false}
    )

    DiskCache.put(tenant_id, list_key, [%{"id" => 1}],
      name: Restdis.Cache,
      reverse_index: %{rows: [{"widgets", 1}], list?: true}
    )

    DiskCache.put(tenant_id, expired_key, %{"id" => 2},
      name: Restdis.Cache,
      ttl_ms: -1,
      reverse_index: %{rows: [{"widgets", 2}], list?: false}
    )

    assert Enum.sort(DiskCache.reverse_index_entries(Restdis.Cache, tenant_id)) ==
             Enum.sort([
               {row_key, %{rows: [{"widgets", 1}], list?: false}},
               {list_key, %{rows: [{"widgets", 1}], list?: true}}
             ])
  end
end
