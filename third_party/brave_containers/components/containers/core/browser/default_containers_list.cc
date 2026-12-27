// Copyright (c) 2026 The Brave Authors. All rights reserved.
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this file,
// You can obtain one at https://mozilla.org/MPL/2.0/.

#include "brave/components/containers/core/browser/default_containers_list.h"

#include "third_party/skia/include/core/SkColor.h"

namespace containers {

std::vector<mojom::ContainerPtr> CreateDefaultContainersList() {
  std::vector<mojom::ContainerPtr> default_containers;

  default_containers.push_back(mojom::Container::New(
      kDefaultContainerIds[0], "Personal", mojom::Icon::kPersonal,
      SkColorSetRGB(0x3F, 0x39, 0xE8)));
  default_containers.push_back(mojom::Container::New(
      kDefaultContainerIds[1], "Work", mojom::Icon::kWork,
      SkColorSetRGB(0xDB, 0x16, 0x37)));
  default_containers.push_back(mojom::Container::New(
      kDefaultContainerIds[2], "Social", mojom::Icon::kSocial,
      SkColorSetRGB(0x8B, 0x2F, 0xC9)));
  default_containers.push_back(mojom::Container::New(
      kDefaultContainerIds[3], "School", mojom::Icon::kSchool,
      SkColorSetRGB(0x16, 0x8F, 0x4E)));

  DCHECK_EQ(default_containers.size(), kDefaultContainerIds.size());

  return default_containers;
}

}  // namespace containers
