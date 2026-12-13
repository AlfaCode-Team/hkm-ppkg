<?php

declare(strict_types=1);

namespace Composer\Plugin;

use Composer\Composer;
use Composer\IO\IOInterface;

/// Composer's own plugin contract, reproduced from its declaration.
///
/// The three methods and their signatures are taken verbatim from composer
/// 2.11.2's `Plugin/PluginInterface.php`; a plugin type-hints against this
/// interface, so the shape has to match or the plugin does not even load.
interface PluginInterface
{
    /// The version ppkg reports as `composer-plugin-api`.
    ///
    /// Composer 2.11.2 declares '2.11.0'. A plugin's
    /// `require.composer-plugin-api` constraint is checked against THIS value,
    /// so claiming a number ppkg has not actually reached the behaviour of
    /// would load plugins written against an API that is not here. ppkg pins it
    /// to the composer release its parity corpus is recorded against, and
    /// `ppkg compat` reports the pin.
    public const PLUGIN_API_VERSION = '2.11.0';

    public function activate(Composer $composer, IOInterface $io);

    public function deactivate(Composer $composer, IOInterface $io);

    public function uninstall(Composer $composer, IOInterface $io);
}
