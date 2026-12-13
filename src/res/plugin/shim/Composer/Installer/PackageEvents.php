<?php

declare(strict_types=1);

namespace Composer\Installer;

/// Values copied from composer 2.11.2's `Installer/PackageEvents.php`.
class PackageEvents
{
    public const PRE_PACKAGE_INSTALL = 'pre-package-install';
    public const POST_PACKAGE_INSTALL = 'post-package-install';
    public const PRE_PACKAGE_UPDATE = 'pre-package-update';
    public const POST_PACKAGE_UPDATE = 'post-package-update';
    public const PRE_PACKAGE_UNINSTALL = 'pre-package-uninstall';
    public const POST_PACKAGE_UNINSTALL = 'post-package-uninstall';
}
