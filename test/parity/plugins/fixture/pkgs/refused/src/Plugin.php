<?php

namespace Acme\Refused;

use Composer\Composer;
use Composer\IO\IOInterface;
use Composer\Plugin\PluginInterface;

/**
 * A plugin ppkg must REFUSE rather than half-run. `getDownloadManager` is on
 * the shim's refused list: ppkg places packages itself and has no download
 * manager to hand over, so a plugin that reaches for one cannot be served.
 *
 * Composer runs this plugin without complaint. The divergence is deliberate
 * and the harness records BOTH sides, so a change on either one fails the run.
 */
class Plugin implements PluginInterface
{
    public function activate(Composer $composer, IOInterface $io): void
    {
        $dm = $composer->getDownloadManager();
        file_put_contents(getcwd() . '/EVIDENCE-refused.txt', 'got=' . get_class($dm) . "\n");
    }

    public function deactivate(Composer $composer, IOInterface $io): void {}

    public function uninstall(Composer $composer, IOInterface $io): void {}
}
