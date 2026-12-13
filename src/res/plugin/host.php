<?php

declare(strict_types=1);

// The plugin host: the one process in which a composer plugin's code runs.
//
//   php host.php <state.json>
//
// The state document arrives as a FILE, not on stdin, because stdin is the
// bridge back to ppkg (see `Ppkg\Rpc`) and the two cannot share a channel.
//
// ## What this process guarantees
//
// 1. No plugin runs until `preflight.php` has approved it. ppkg performs that
//    comparison and only lists approved plugins in the state document, so if a
//    plugin is here, its required API surface was already matched against the
//    shim. A plugin reaching an `UnsupportedApi` throw at runtime is therefore
//    a PREFLIGHT GAP and is reported as one — it means the static scan missed a
//    call, which is a bug in the scan, not a normal outcome.
//
// 2. A failure stops everything. There is no catch-and-continue: a plugin that
//    threw may have written half its output, and the next plugin running on top
//    of that is how a tree ends up looking finished while being wrong. ppkg
//    records which plugins completed and marks the tree plugin-incomplete.
//
// 3. The plugin's own printing never corrupts the bridge. Each call is wrapped
//    in an output buffer and whatever the plugin printed is forwarded as an
//    `io.write`. Direct `fwrite(STDOUT, ...)` from a plugin WOULD corrupt it;
//    that is a declared divergence rather than something guarded here, because
//    replacing this process's stdout leaves a PHP fatal nowhere to go.

require __DIR__ . '/ppkg.php';

use Composer\Composer;
use Composer\Config;
use Composer\EventDispatcher\EventDispatcher;
use Composer\EventDispatcher\EventSubscriberInterface;
use Composer\Installer\InstallationManager;
use Composer\IO\PpkgIO;
use Composer\Package\AliasPackage;
use Composer\Package\Package;
use Composer\Package\RootPackage;
use Composer\Plugin\PluginInterface;
use Composer\Repository\InstalledRepository;
use Composer\Repository\RepositoryManager;
use Composer\Script\Event as ScriptEvent;
use Ppkg\Bridge;
use Ppkg\UnsupportedApi;

/// The shim's own classes: a plain PSR-4 mapping onto `shim/`.
///
/// Deliberately registered BEFORE the project's autoloader and with `prepend`,
/// so that a `Composer\...` class always resolves to the shim. A project that
/// happens to have composer/composer in its own vendor tree — which is common,
/// as a dev dependency — would otherwise load the REAL classes into this
/// process, and the plugin would then be talking to a half-built real composer
/// instead of a complete shim. That is the single worst way this could fail,
/// because it would look like it was working.
spl_autoload_register(static function (string $class): void {
    foreach (['Composer\\' => __DIR__ . '/shim/Composer/'] as $prefix => $dir) {
        if (!str_starts_with($class, $prefix)) {
            continue;
        }
        $rel = str_replace('\\', '/', substr($class, \strlen($prefix)));
        $path = $dir . $rel . '.php';
        if (is_file($path)) {
            require $path;
            return;
        }
    }
}, true, true);

/// The plugin subtree's own autoload rules.
///
/// ppkg computes the map; these two just register it. Kept as explicit
/// registries rather than one closure per rule so that a later plugin adding a
/// prefix cannot shadow an earlier one's directory list — composer resolves a
/// PSR-4 prefix against EVERY registered directory, in registration order, and
/// stopping at the first registered closure would break that.

/** @var array<string, string> class => file */
$GLOBALS['ppkg_classmap'] = [];
/** @var array<string, list<string>> prefix => dirs */
$GLOBALS['ppkg_psr4'] = [];

function ppkg_class_file(string $class, string $file): void
{
    $GLOBALS['ppkg_classmap'][ltrim($class, '\\')] = $file;
}

function ppkg_psr4(string $prefix, array $dirs): void
{
    $prefix = ltrim($prefix, '\\');
    foreach ($dirs as $dir) {
        $GLOBALS['ppkg_psr4'][$prefix][] = rtrim((string) $dir, '/');
    }
}

spl_autoload_register(static function (string $class): void {
    $class = ltrim($class, '\\');
    if (isset($GLOBALS['ppkg_classmap'][$class])) {
        require $GLOBALS['ppkg_classmap'][$class];
        return;
    }
    foreach ($GLOBALS['ppkg_psr4'] as $prefix => $dirs) {
        if ($prefix !== '' && !str_starts_with($class, $prefix)) {
            continue;
        }
        $rel = str_replace('\\', '/', substr($class, \strlen($prefix)));
        foreach ($dirs as $dir) {
            $path = $dir . '/' . $rel . '.php';
            if (is_file($path)) {
                require $path;
                return;
            }
        }
    }
});

/** @return never */
function ppkg_fail(string $stage, string $message, ?string $plugin = null): void
{
    try {
        Bridge::get()->call('host.failed', [
            'stage' => $stage,
            'plugin' => $plugin,
            'message' => $message,
        ]);
    } catch (\Throwable) {
        // The bridge itself is what failed. stderr is still ours.
        fwrite(STDERR, 'ppkg plugin host: ' . $message . "\n");
    }
    exit(1);
}

$stateFile = $argv[1] ?? null;
if ($stateFile === null || !is_file($stateFile)) {
    fwrite(STDERR, "ppkg plugin host: usage: host.php <state.json>\n");
    exit(2);
}
$state = json_decode((string) file_get_contents($stateFile), true);
if (!\is_array($state)) {
    fwrite(STDERR, 'ppkg plugin host: the state document is not a JSON object: ' . json_last_error_msg() . "\n");
    exit(2);
}
if (($state['protocol'] ?? null) !== 1) {
    fwrite(STDERR, 'ppkg plugin host: unsupported state protocol ' . var_export($state['protocol'] ?? null, true) . "\n");
    exit(2);
}

// ── the object graph ─────────────────────────────────────────────────────────

$io = new PpkgIO(
    verbose: (bool) ($state['verbose'] ?? false),
    debug: (bool) ($state['debug'] ?? false),
);

/** @var array<string, Package> $byName */
$byName = [];
$packages = [];
foreach ($state['packages'] ?? [] as $row) {
    if (!\is_array($row)) {
        continue;
    }
    $pkg = isset($row['alias-of']) && \is_array($row['alias-of'])
        ? new AliasPackage(new Package($row['alias-of']), $row)
        : new Package($row);
    $packages[] = $pkg;
    $byName[$pkg->getName()] = $pkg;
}

$rootData = $state['root'] ?? [];
$root = new RootPackage(\is_array($rootData) ? $rootData : []);

$composer = new Composer(
    $root,
    new Config(),
    new InstallationManager(),
    new RepositoryManager(new InstalledRepository($packages)),
    $dispatcher = new EventDispatcher(),
);

// ── activation ───────────────────────────────────────────────────────────────

/// Run one piece of plugin code with its output captured.
///
/// `ob_start` with no callback, then an explicit fetch: a callback-based buffer
/// would be invoked DURING the bridge write and reenter it.
function ppkg_guarded(callable $fn, PpkgIO $io): mixed
{
    ob_start();
    try {
        return $fn();
    } finally {
        $printed = ob_get_clean();
        if (\is_string($printed) && $printed !== '') {
            $io->write($printed, newline: false);
        }
    }
}

$activated = [];
$pluginObjects = [];

foreach ($state['plugins'] ?? [] as $entry) {
    if (!\is_array($entry)) {
        continue;
    }
    $name = (string) ($entry['name'] ?? '');

    // The plugin's own code and its dependencies. ppkg computed this subtree
    // the way composer's PluginManager does — the plugin package plus the
    // packages it requires, NOT the whole project autoloader, and with the root
    // package's `files` entries removed so that requiring them here cannot run
    // the application's bootstrap.
    foreach ($entry['classmap'] ?? [] as $class => $file) {
        if (\is_string($file) && is_file($file)) {
            ppkg_class_file((string) $class, $file);
        }
    }
    foreach ($entry['psr4'] ?? [] as $prefix => $dirs) {
        ppkg_psr4((string) $prefix, \is_array($dirs) ? $dirs : [(string) $dirs]);
    }
    foreach ($entry['files'] ?? [] as $file) {
        if (\is_string($file) && is_file($file)) {
            require_once $file;
        }
    }

    foreach ($entry['classes'] ?? [] as $class) {
        $class = ltrim((string) $class, '\\');
        if (!class_exists($class)) {
            ppkg_fail('load', 'the plugin\'s entry class ' . $class . ' could not be loaded. ppkg looked in the autoload rules of ' . $name . ' and its dependencies.', $name);
        }
        if (!is_a($class, PluginInterface::class, true)) {
            ppkg_fail('load', $class . ' does not implement Composer\\Plugin\\PluginInterface.', $name);
        }

        try {
            /** @var PluginInterface $plugin */
            $plugin = new $class();
            ppkg_guarded(static fn () => $plugin->activate($composer, $io), $io);
        } catch (UnsupportedApi $e) {
            ppkg_fail('activate', $e->getMessage(), $name);
        } catch (\Throwable $e) {
            ppkg_fail('activate', $class . '::activate() threw ' . $e::class . ': ' . $e->getMessage(), $name);
        }

        if ($plugin instanceof EventSubscriberInterface) {
            $dispatcher->addSubscriber($plugin);
        }
        $pluginObjects[] = ['name' => $name, 'class' => $class, 'plugin' => $plugin];
        $activated[] = ['name' => $name, 'class' => $class];
    }
}

// ── dispatch ─────────────────────────────────────────────────────────────────

$raised = $state['events'] ?? [];
$subscribed = $dispatcher->subscribedEventNames();
$unraised = array_values(array_diff($subscribed, \is_array($raised) ? $raised : []));

// The one point in this process at which ppkg does work: the autoloader dump.
//
// A plugin may change the root package's `autoload` or `extra` from
// `activate()` or from a `pre-autoload-dump` handler, and ppkg has to dump
// AFTER that and still raise `post-autoload-dump` to the same plugin objects.
// So the host pauses here and asks, rather than ppkg running two hosts: two
// would call `activate()` twice and lose whatever the first stored.
$dumpAfter = \is_string($state['dump-after'] ?? null) ? $state['dump-after'] : null;
$dumped = false;

$ran = [];
foreach (\is_array($raised) ? $raised : [] as $eventName) {
    $eventName = (string) $eventName;
    foreach ($dispatcher->listenersFor($eventName) as $listener) {
        $event = new ScriptEvent(
            $eventName,
            $composer,
            $io,
            (bool) ($state['dev'] ?? true),
        );
        $subscriber = $listener['subscriber'];
        $method = $listener['method'];
        if (!method_exists($subscriber, $method)) {
            ppkg_fail('dispatch', $subscriber::class . ' subscribed ' . $eventName . ' to ' . $method . '(), which it does not define.');
        }
        try {
            ppkg_guarded(static fn () => $subscriber->{$method}($event), $io);
        } catch (UnsupportedApi $e) {
            ppkg_fail('dispatch', $e->getMessage() . ' (raised while handling ' . $eventName . ')');
        } catch (\Throwable $e) {
            ppkg_fail('dispatch', $subscriber::class . '::' . $method . '() threw ' . $e::class . ' while handling ' . $eventName . ': ' . $e->getMessage());
        }
        $ran[] = ['event' => $eventName, 'handler' => $subscriber::class . '::' . $method];
        if ($event->isPropagationStopped()) {
            break;
        }
    }

    // After this event's listeners, not before: a `pre-autoload-dump` handler
    // that rewrites the root autoload has to be the thing the dump sees. The
    // call is made even when the event had no listeners at all, because the
    // dump is ppkg's work and does not depend on a plugin asking for it.
    if ($dumpAfter !== null && $eventName === $dumpAfter && !$dumped) {
        $dumped = true;
        try {
            Bridge::get()->call('host.dump', []);
        } catch (\Throwable $e) {
            ppkg_fail('dispatch', 'ppkg refused to dump the autoloader: ' . $e->getMessage());
        }
    }
}

// `dump-after` named an event that was never raised. Nothing here can recover
// from that — the autoloader would be dumped by the caller with the plugin's
// changes recorded and not applied, which is the state the project's rules
// call the worst available one — so it stops the run and says which event.
if ($dumpAfter !== null && !$dumped) {
    ppkg_fail('dispatch', 'the state document asked for the autoloader to be dumped after "' . $dumpAfter . '", which was not in the raised events.');
}

Bridge::get()->call('host.done', [
    'activated' => $activated,
    'ran' => $ran,
    // Events a plugin asked for that ppkg never raises. Reported rather than
    // swallowed: a handler that is registered and never called is a plugin
    // which loads cleanly and does nothing, and that looks like success.
    'unraised' => $unraised,
]);
exit(0);
