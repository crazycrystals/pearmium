// Copyright (c) 2025 The Brave Authors. All rights reserved.
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this file,
// You can obtain one at https://mozilla.org/MPL/2.0/.

#include "brave/components/containers/core/browser/prefs.h"

#include <string_view>
#include <utility>

#include "base/logging.h"
#include "brave/components/containers/core/browser/pref_names.h"
#include "brave/components/containers/core/common/features.h"
#include "brave/components/containers/core/mojom/containers.mojom.h"
#include "components/prefs/pref_service.h"
#include "components/prefs/scoped_user_pref_update.h"

namespace containers {

namespace {

constexpr char kContainerIdKey[] = "container_id";
constexpr char kTemporaryContainerKey[] = "temporary_container";
constexpr char kAskEachTimeKey[] = "ask_each_time";

bool IsValidContainerId(std::string_view id) {
  if (id.empty() || id.size() > 64 || id.find("..") != std::string_view::npos) {
    return false;
  }
  for (char c : id) {
    // Match storage_partition_utils.cc and GURL::scheme() normalization strictly:
    // lowercase ASCII alphanumeric and '-' only (rejects '_' and uppercase).
    const bool ok = (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-';
    if (!ok) {
      return false;
    }
  }
  return true;
}

mojom::ContainerPtr ContainerFromDict(const base::DictValue& dict) {
  auto* id = dict.FindString("id");
  auto* name = dict.FindString("name");
  auto icon = dict.FindInt("icon");
  auto background_color = dict.FindInt("background_color");
  if (!id || !name || !icon.has_value() || !background_color.has_value()) {
    LOG(ERROR) << "Container is missing id, name, icon, or background_color";
    return nullptr;
  }
  if (!IsValidContainerId(*id)) {
    LOG(ERROR) << "Container has invalid id";
    return nullptr;
  }
  if (name->empty() || name->size() > 64) {
    LOG(ERROR) << "Container has invalid name length";
    return nullptr;
  }
  for (size_t i = 0; i < name->size(); ++i) {
    const unsigned char c = static_cast<unsigned char>((*name)[i]);
    if (c < 0x20 || c == 0x7F) {
      LOG(ERROR) << "Container name contains control character";
      return nullptr;
    }
    // Reject UTF-8 bidirectional override/isolate characters (U+202A..U+202E, U+2066..U+2069).
    if (c == 0xE2 && i + 2 < name->size()) {
      const unsigned char b1 = static_cast<unsigned char>((*name)[i + 1]);
      const unsigned char b2 = static_cast<unsigned char>((*name)[i + 2]);
      if ((b1 == 0x80 && b2 >= 0xAA && b2 <= 0xAE) ||
          (b1 == 0x81 && b2 >= 0xA6 && b2 <= 0xA9)) {
        LOG(ERROR) << "Container name contains bidi override";
        return nullptr;
      }
    }
  }
  if (*icon < 0 || *icon > static_cast<int>(mojom::Icon::kMaxValue)) {
    LOG(ERROR) << "Container has out-of-range icon";
    return nullptr;
  }
  const uint32_t opaque_color =
      static_cast<uint32_t>(*background_color) | 0xFF000000u;

  return mojom::Container::New(*id, *name, static_cast<mojom::Icon>(*icon),
                               static_cast<int>(opaque_color));
}

base::DictValue ContainerToDict(const mojom::ContainerPtr& container) {
  return base::DictValue()
      .Set("id", container->id)
      .Set("name", container->name)
      .Set("icon", std::to_underlying(container->icon))
      .Set("background_color", static_cast<int>(container->background_color));
}

std::vector<mojom::ContainerPtr> GetContainersFromList(
    const base::ListValue& list) {
  std::vector<mojom::ContainerPtr> containers;
  for (const auto& container : list) {
    if (!container.is_dict()) {
      LOG(ERROR) << "Container is not a dictionary";
      continue;
    }

    if (auto parsed = ContainerFromDict(container.GetDict())) {
      containers.push_back(std::move(parsed));
    }
  }
  return containers;
}

}  // namespace

std::vector<mojom::ContainerPtr> GetContainersFromPrefs(
    const PrefService& prefs) {
  CHECK(base::FeatureList::IsEnabled(features::kContainers));
  return GetContainersFromList(prefs.GetList(prefs::kContainersList));
}

mojom::ContainerPtr GetContainerFromPrefs(const PrefService& prefs,
                                          std::string_view id) {
  CHECK(base::FeatureList::IsEnabled(features::kContainers));
  for (auto& container : GetContainersFromPrefs(prefs)) {
    if (container->id == id) {
      return std::move(container);
    }
  }
  return nullptr;
}

void SetContainersToPrefs(const std::vector<mojom::ContainerPtr>& containers,
                          PrefService& prefs) {
  CHECK(base::FeatureList::IsEnabled(features::kContainers));
  prefs.SetList(prefs::kContainersList,
                ConvertContainersToListValue(containers));
}

std::vector<mojom::ContainerPtr> GetLocallyUsedContainersFromPrefs(
    const PrefService& prefs) {
  CHECK(base::FeatureList::IsEnabled(features::kContainers));
  std::vector<mojom::ContainerPtr> containers;
  for (const auto item : prefs.GetDict(prefs::kLocallyUsedContainers)) {
    if (!item.second.is_dict()) {
      LOG(ERROR) << "Used container snapshot is not a dictionary";
      continue;
    }

    if (auto parsed = ContainerFromDict(item.second.GetDict())) {
      containers.push_back(std::move(parsed));
    }
  }
  return containers;
}

mojom::ContainerPtr GetLocallyUsedContainerFromPrefs(const PrefService& prefs,
                                                     std::string_view id) {
  CHECK(base::FeatureList::IsEnabled(features::kContainers));
  if (const auto* value =
          prefs.GetDict(prefs::kLocallyUsedContainers).FindDict(id)) {
    return ContainerFromDict(*value);
  }
  return nullptr;
}

void SetLocallyUsedContainerToPrefs(const mojom::ContainerPtr& container,
                                    PrefService& prefs) {
  CHECK(base::FeatureList::IsEnabled(features::kContainers));
  CHECK(container);
  ScopedDictPrefUpdate update(&prefs, prefs::kLocallyUsedContainers);
  update->Set(container->id, ContainerToDict(container));
}

bool HasLocallyUsedContainerInPrefs(const PrefService& prefs,
                                    std::string_view id) {
  CHECK(base::FeatureList::IsEnabled(features::kContainers));
  return prefs.GetDict(prefs::kLocallyUsedContainers).contains(id);
}

void RemoveLocallyUsedContainerFromPrefs(std::string_view id,
                                         PrefService& prefs) {
  CHECK(base::FeatureList::IsEnabled(features::kContainers));
  if (!prefs.GetDict(prefs::kLocallyUsedContainers).contains(id)) {
    return;
  }

  ScopedDictPrefUpdate update(&prefs, prefs::kLocallyUsedContainers);
  update->Remove(id);
}

base::ListValue ConvertContainersToListValue(
    const std::vector<mojom::ContainerPtr>& containers) {
  base::ListValue list;
  for (const auto& container : containers) {
    list.Append(ContainerToDict(container));
  }
  return list;
}

mojom::NewTabTargetPtr GetNewTabTargetFromPrefs(const PrefService& prefs) {
  CHECK(base::FeatureList::IsEnabled(features::kContainers));
  const base::DictValue& dict = prefs.GetDict(prefs::kNewTabTarget);
  if (const std::string* container_id = dict.FindString(kContainerIdKey);
      container_id && !container_id->empty()) {
    return mojom::NewTabTarget::NewContainerId(*container_id);
  }
  if (dict.FindBool(kTemporaryContainerKey).value_or(false)) {
    return mojom::NewTabTarget::NewTemporaryContainer(true);
  }
  if (dict.FindBool(kAskEachTimeKey).value_or(false)) {
    return mojom::NewTabTarget::NewAskEachTime(true);
  }
  return nullptr;
}

void SetNewTabTargetToPrefs(const mojom::NewTabTargetPtr& target,
                            PrefService& prefs) {
  CHECK(base::FeatureList::IsEnabled(features::kContainers));
  base::DictValue dict;
  if (target) {
    switch (target->which()) {
      case mojom::NewTabTarget::Tag::kContainerId:
        dict.Set(kContainerIdKey, target->get_container_id());
        break;
      case mojom::NewTabTarget::Tag::kTemporaryContainer:
        dict.Set(kTemporaryContainerKey, true);
        break;
      case mojom::NewTabTarget::Tag::kAskEachTime:
        dict.Set(kAskEachTimeKey, true);
        break;
    }
  }
  prefs.SetDict(prefs::kNewTabTarget, std::move(dict));
}

}  // namespace containers
