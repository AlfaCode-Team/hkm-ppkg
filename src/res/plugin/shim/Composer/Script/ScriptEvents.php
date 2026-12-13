<?php

declare(strict_types=1);

namespace Composer\Script;

/// Values copied from composer 2.11.2's `Script/ScriptEvents.php`.
///
/// The CONSTANT is what a plugin subscribes with, so a wrong string here means
/// a handler that is registered under a name nothing ever raises — a plugin
/// that loads, reports no error, and never runs. Which events ppkg actually
/// raises is a separate question, answered by the host: an event a plugin
/// subscribes to that ppkg does not raise is reported, not ignored.
class ScriptEvents
{
    public const PRE_INSTALL_CMD = 'pre-install-cmd';
    public const POST_INSTALL_CMD = 'post-install-cmd';
    public const PRE_UPDATE_CMD = 'pre-update-cmd';
    public const POST_UPDATE_CMD = 'post-update-cmd';
    public const PRE_STATUS_CMD = 'pre-status-cmd';
    public const POST_STATUS_CMD = 'post-status-cmd';
    public const PRE_AUTOLOAD_DUMP = 'pre-autoload-dump';
    public const POST_AUTOLOAD_DUMP = 'post-autoload-dump';
    public const POST_ROOT_PACKAGE_INSTALL = 'post-root-package-install';
    public const POST_CREATE_PROJECT_CMD = 'post-create-project-cmd';
    public const PRE_ARCHIVE_CMD = 'pre-archive-cmd';
    public const POST_ARCHIVE_CMD = 'post-archive-cmd';
}
