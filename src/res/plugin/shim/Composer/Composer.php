<?php

declare(strict_types=1);

namespace Composer;

use Ppkg\UnsupportedApi;

/// The object every plugin receives as `activate()`'s first argument.
///
/// It is a façade over what ppkg already knows, not a port of composer's own
/// `Composer`: the members that answer from recorded state answer, and the
/// members that would need composer's downloader, installer or autoload
/// generator throw with their own name in them. `preflight.php` asks which of
/// those a plugin touches BEFORE it is allowed to run, so a plugin reaching one
/// of these throws is a preflight gap to be reported, not a routine occurrence.
class Composer extends PartialComposer
{
    /// What ppkg reports as its composer version.
    ///
    /// Reported as composer's version, not ppkg's, because plugins compare it
    /// against composer releases — `symfony/flex` and others branch on it. The
    /// value is the composer release ppkg's parity corpus is recorded against,
    /// and `ppkg compat` says so out loud rather than letting a plugin believe
    /// it is talking to an upstream build.
    public const VERSION = '2.11.2';
    public const BRANCH_ALIAS_VERSION = '';
    public const RELEASE_DATE = '';
    public const SOURCE_VERSION = '';

    public const RUNTIME_API_VERSION = '2.2.2';

    /// Every one of these is declared on `PartialComposer` — see the note
    /// there. This class adds only what composer's own `Composer` adds.
    public static function getVersion(): string
    {
        return self::VERSION;
    }

    public function getLocker()
    {
        throw new UnsupportedApi(
            'Composer\\Composer::getLocker()',
            'ppkg writes and reads the lock in Zig (lock.zig / lockwrite.zig) and does not expose a Locker object; a plugin needing lock data should be told what it needs so ppkg can add it to the state document.'
        );
    }

    public function getDownloadManager()
    {
        throw new UnsupportedApi(
            'Composer\\Composer::getDownloadManager()',
            'ppkg downloads in Zig (fetch.zig) and the tree is already placed before plugins run.'
        );
    }

    public function getArchiveManager()
    {
        throw new UnsupportedApi(
            'Composer\\Composer::getArchiveManager()',
            'ppkg archives in Zig (pack.zig); use `ppkg archive`.'
        );
    }

    public function getAutoloadGenerator()
    {
        throw new UnsupportedApi(
            'Composer\\Composer::getAutoloadGenerator()',
            'ppkg generates the autoloader in Zig (autoload.zig). A plugin that wants an extra autoload rule should set it through the root package\'s setAutoload(), which ppkg DOES honour because the dump has not run yet.'
        );
    }

    public function getPluginManager()
    {
        throw new UnsupportedApi(
            'Composer\\Composer::getPluginManager()',
            'ppkg activates plugins from its own host; a plugin cannot register another plugin here.'
        );
    }
}
