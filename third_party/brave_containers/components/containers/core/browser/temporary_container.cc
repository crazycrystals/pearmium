// Copyright (c) 2026 The Brave Authors. All rights reserved.
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this file,
// You can obtain one at https://mozilla.org/MPL/2.0/.

#include "brave/components/containers/core/browser/temporary_container.h"

#include <array>
#include <optional>
#include <string>

#include "base/check.h"
#include "base/rand_util.h"
#include "base/strings/strcat.h"
#include "base/strings/string_split.h"
#include "base/strings/string_util.h"
#include "base/uuid.h"
#include "brave/components/containers/core/mojom/containers.mojom-shared.h"
#include "brave/components/containers/core/mojom/containers.mojom.h"
#include "third_party/skia/include/core/SkColor.h"

namespace containers {
namespace {

// Generates a random readable temporary container name without bip39wally.
std::string GenerateTemporaryContainerName() {
  static constexpr auto kAdjectives = std::to_array<std::string_view>({
      "Amber", "Birch", "Brave", "Cedar", "Clear", "Coral", "Crisp", "Drift",
      "Ember", "Fable", "Frost", "Glass", "Grove", "Harbor", "Ivory", "Jade",
      "Linen", "Maple", "Misty", "North", "Opal", "Quiet", "River", "Slate",
      "Solar", "Stone", "Swift", "Tidal", "Velvet", "Willow", "Winter", "Wren",
  });
  static constexpr auto kNouns = std::to_array<std::string_view>({
      "acorn", "anchor", "arch", "basin", "brook", "cairn", "cove", "crane",
      "dune", "fern", "field", "finch", "flora", "glade", "heath", "inlet",
      "isle", "knoll", "larch", "ledge", "marsh", "meadow", "moss", "peak",
      "pine", "plume", "ridge", "shoal", "spruce", "trail", "vale", "wave",
  });
  return base::StrCat(
      {base::RandomChoice(kAdjectives), " ", base::RandomChoice(kNouns)});
}

// Picks a random container icon from the available icons.
mojom::Icon PickTemporaryContainerIcon() {
  static constexpr auto kIconIds = std::to_array({
      mojom::Icon::kPersonal,
      mojom::Icon::kWork,
      mojom::Icon::kShopping,
      mojom::Icon::kSocial,
      mojom::Icon::kEvents,
      mojom::Icon::kBanking,
      mojom::Icon::kStar,
      mojom::Icon::kTravel,
      mojom::Icon::kSchool,
      mojom::Icon::kPrivate,
      mojom::Icon::kMessaging,
  });
  return base::RandomChoice(kIconIds);
}

// Picks a random container background color from the available colors.
SkColor PickTemporaryContainerBackground() {
  static constexpr auto kBackgroundColors = std::to_array<SkColor>({
      SkColorSetRGB(0xDB, 0x16, 0x37),  // Red60
      SkColorSetRGB(0xDC, 0x5D, 0x09),  // Orange60
      SkColorSetRGB(0xC2, 0x8F, 0x00),  // Yellow60
      SkColorSetRGB(0x16, 0x8F, 0x4E),  // Green60
      SkColorSetRGB(0x0E, 0x8E, 0x8E),  // Teal60
      SkColorSetRGB(0x3F, 0x39, 0xE8),  // Blue60
      SkColorSetRGB(0x8B, 0x2F, 0xC9),  // Purple60
      SkColorSetRGB(0xCC, 0x1D, 0x86),  // Pink60
  });
  return base::RandomChoice(kBackgroundColors);
}

}  // namespace

bool IsTemporaryContainerId(std::string_view container_id) {
  // Temporary container ids are prefixed with "t-" and must only contain safe
  // storage-partition characters (alphanumeric or hyphen) after the prefix.
  if (container_id.size() <= kTemporaryContainerIdPrefix.size() ||
      container_id.size() > 64 ||
      container_id.find("..") != std::string_view::npos ||
      !container_id.starts_with(kTemporaryContainerIdPrefix)) {
    return false;
  }
  for (char c : container_id) {
    if (!((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-')) {
      return false;
    }
  }
  return true;
}

mojom::ContainerPtr CreateTemporaryContainer(
    std::optional<std::string_view> name) {
  return mojom::Container::New(
      base::StrCat({kTemporaryContainerIdPrefix,
                    base::Uuid::GenerateRandomV4().AsLowercaseString()}),
      name ? std::string(*name) : GenerateTemporaryContainerName(),
      PickTemporaryContainerIcon(), PickTemporaryContainerBackground());
}

}  // namespace containers
