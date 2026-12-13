<?php

declare(strict_types=1);

namespace Composer\Package;

/// composer distinguishes `Package` from `CompletePackage` by whether the
/// metadata fields are present. ppkg's state document always carries them when
/// it has them, so the distinction is a type name only — kept because plugins
/// type-hint it.
class CompletePackage extends Package
{
}
