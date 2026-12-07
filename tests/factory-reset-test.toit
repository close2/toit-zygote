// Copyright (C) 2023 Kasper Lund.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the LICENSE file.

import expect show *
import system.storage

import zygote show ConfigStore
import zygote.mode as mode

import .fake-platform

main:
  test-config-store
  test-factory-reset
  test-reset-without-reboot-and-failing-wifi
  test-all-flash-regions
  test-device-platform-flash-regions
  test-in-use-region-retried-after-reboot
  test-interrupted-reset
  test-invalid-arguments

test-config-store:
  state := fake-state
  store := ConfigStore.open "com.example.app" --state=state
  store["a"] = 1
  store["b"] = "two"
  store["a"] = 3
  expect-equals 3 store["a"]
  expect-equals ["a", "b"] store.keys.sort
  store.remove "b"
  expect-null (store.get "b")
  expect-equals 42 (store.get "b" --if-absent=: 42)
  expect-equals ["a"] store.keys

  // Reopening sees the recorded keys.
  reopened := ConfigStore.open "com.example.app" --state=state
  expect-equals ["a"] reopened.keys
  expect-equals 3 reopened["a"]

  expect-throw "INVALID_ARGUMENT: reserved key": store[mode.STORE-INDEX-KEY] = 1
  expect-throw "INVALID_ARGUMENT: reserved bucket path":
    ConfigStore.open mode.ModeState.BUCKET-PATH --state=state

test-factory-reset:
  state := fake-state
  platform := fake-platform state

  store1 := ConfigStore.open "com.example.app" --state=state
  store1["token"] = "secret"
  store1["calibration"] = [1, 2, 3]
  store2 := ConfigStore.open "com.example.other" --state=state
  store2["x"] = true

  explicit := platform.open-bucket "legacy-bucket"
  explicit["api-key"] = "k"
  explicit["keep-me"] = "unlisted keys survive"

  platform.regions = ["log-region", "other-region"]
  state.mark-wifi-configured
  state.run-setup
  expect-not state.is-running
  reboots-before := platform.reboots
  platform.opened-buckets.clear

  state.factory-reset
      --buckets={"legacy-bucket": ["api-key", "missing-key"]}
      --regions=["log-region"]

  expect-equals 3 platform.opened-buckets.size
  expect (platform.opened-buckets.every: it.is-closed)

  expect-equals reboots-before + 1 platform.reboots
  expect-equals 1 platform.wifi-resets
  expect-equals ["log-region"] platform.deleted-regions

  expect-null (store1.get "token")
  expect-null (store1.get "calibration")
  expect-null (store2.get "x")
  expect-equals [] (ConfigStore.open "com.example.app" --state=state).keys
  expect-null (explicit.get "api-key")
  expect-equals "unlisted keys survive" (explicit.get "keep-me")

  expect state.is-running
  expect-not state.has-wifi-configuration
  expect-not state.complete-pending-factory-reset

test-reset-without-reboot-and-failing-wifi:
  state := fake-state
  platform := fake-platform state
  platform.wifi-reset-throws = true
  store := ConfigStore.open "com.example.app" --state=state
  store["k"] = "v"
  state.factory-reset --no-reboot
  expect-equals 0 platform.reboots
  expect-equals 1 platform.wifi-resets
  expect-null (store.get "k")

test-all-flash-regions:
  state := fake-state
  platform := fake-platform state
  platform.regions = ["a", "b", "c"]
  state.factory-reset --all-flash-regions --no-reboot
  expect-equals ["a", "b", "c"] platform.deleted-regions

test-device-platform-flash-regions:
  platform := mode.DevicePlatform
  suffix := "$(random)"
  name1 := "zygote-test-r1-$suffix"
  name2 := "zygote-test-r2-$suffix"
  r1/storage.Region? := storage.Region.open --flash name1 --capacity=4096
  r2/storage.Region? := storage.Region.open --flash name2 --capacity=4096
  try:
    expect-throw "ALREADY_IN_USE": platform.delete-flash-region name1
    r1.close
    r1 = null
    r2.close
    r2 = null

    listed := platform.list-flash-regions
    expect (listed.contains name1)
    expect (listed.contains name2)
    expect-not (listed.any: it.starts-with "flash:")

    platform.delete-flash-region name1
    platform.delete-flash-region "flash:$name2"

    after := platform.list-flash-regions
    expect-not (after.contains name1)
    expect-not (after.contains name2)
    raw := storage.Region.list --flash
    expect-not (raw.contains "flash:$name1")
    expect-not (raw.contains "flash:$name2")
  finally:
    if r1: catch: r1.close
    if r2: catch: r2.close
    catch: storage.Region.delete --flash name1
    catch: storage.Region.delete --flash name2

test-in-use-region-retried-after-reboot:
  // --all-flash-regions keeps the plan pending when a region is in use.
  state := fake-state
  platform := fake-platform state
  store := ConfigStore.open "com.example.app" --state=state
  store["k"] = "v"
  state.mark-wifi-configured
  platform.regions = ["open-region", "closed-region"]
  platform.in-use-regions.add "open-region"

  state.factory-reset --all-flash-regions
  expect-equals 1 platform.reboots
  expect-equals ["closed-region"] platform.deleted-regions
  expect-null (store.get "k")
  expect-not state.has-wifi-configuration

  // After reboot, the region handle is released and the retry deletes it.
  platform.in-use-regions.clear
  resumed := mode.ModeState --platform=platform
  expect resumed.complete-pending-factory-reset
  expect-equals ["closed-region", "open-region"] platform.deleted-regions
  expect-not resumed.complete-pending-factory-reset

  // Explicit --regions (including flash: URI) also retries only remaining regions.
  state = fake-state
  platform = fake-platform state
  platform.regions = ["open-region", "closed-region"]
  platform.in-use-regions.add "open-region"

  state.factory-reset --regions=["flash:open-region", "closed-region"]
  expect-equals 1 platform.reboots
  expect-equals ["closed-region"] platform.deleted-regions

  platform.in-use-regions.clear
  resumed = mode.ModeState --platform=platform
  expect resumed.complete-pending-factory-reset
  expect-equals ["closed-region", "open-region"] platform.deleted-regions
  expect-not resumed.complete-pending-factory-reset

test-interrupted-reset:
  state := fake-state
  platform := fake-platform state
  store := ConfigStore.open "com.example.app" --state=state
  store["k"] = "v"
  state.mark-wifi-configured

  // Simulate a power loss right after the plan was persisted.
  zygote-bucket := platform.open-bucket mode.ModeState.BUCKET-PATH
  zygote-bucket["reset-pending"] = {"buckets": {:}, "regions": ["r"], "all-flash-regions": false}

  // The next boot resumes the reset.
  resumed := mode.ModeState --platform=platform
  expect resumed.complete-pending-factory-reset
  expect-null (store.get "k")
  expect-equals ["r"] platform.deleted-regions
  expect-not resumed.has-wifi-configuration
  expect-not resumed.complete-pending-factory-reset

test-invalid-arguments:
  state := fake-state
  expect-throw "INVALID_ARGUMENT: bucket keys must be a list of strings":
    state.factory-reset --buckets={"b": "not-a-list"} --no-reboot
  expect-throw "INVALID_ARGUMENT: bucket keys must be a list of strings":
    state.factory-reset --buckets={"b": [1]} --no-reboot
  expect-throw "INVALID_ARGUMENT: region paths must be strings":
    state.factory-reset --regions=[1] --no-reboot
  // Nothing was started.
  expect-not state.complete-pending-factory-reset
