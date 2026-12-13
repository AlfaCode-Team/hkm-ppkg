<?php

namespace Acme\Hello;

use Composer\Composer;
use Composer\EventDispatcher\EventSubscriberInterface;
use Composer\IO\IOInterface;
use Composer\Plugin\PluginInterface;
use Composer\Script\ScriptEvents;

/**
 * The fixture plugin. It does the three things a plugin is for, and each one
 * leaves a file behind so the harness can compare the two tools' answers:
 *
 *   1. it MUTATES the root package from `pre-autoload-dump`, adding a psr-4
 *      rule that is not in composer.json. The rule has to reach the generated
 *      autoloader, and a class under it has to load — that is the whole point
 *      of running plugin code before the dump rather than after.
 *   2. it reads the INSTALL PATH of a package out of the installation manager
 *      at `post-install-cmd`, which only answers once packages are placed.
 *   3. it records every event it receives, in order, into EVENTS.txt.
 */
class Plugin implements PluginInterface, EventSubscriberInterface
{
    /** @var Composer */
    private $composer;

    /** @var IOInterface */
    private $io;

    public function activate(Composer $composer, IOInterface $io): void
    {
        $this->composer = $composer;
        $this->io = $io;
        $this->note('activate');
        $io->write('acme/hello activated');
    }

    public function deactivate(Composer $composer, IOInterface $io): void
    {
        $this->note('deactivate');
    }

    public function uninstall(Composer $composer, IOInterface $io): void
    {
        $this->note('uninstall');
    }

    public static function getSubscribedEvents(): array
    {
        return [
            ScriptEvents::PRE_AUTOLOAD_DUMP => 'onPre',
            ScriptEvents::POST_AUTOLOAD_DUMP => 'onPost',
            ScriptEvents::POST_INSTALL_CMD => 'onInstalled',
            ScriptEvents::POST_UPDATE_CMD => 'onUpdated',
        ];
    }

    public function onPre($event): void
    {
        $this->note('pre-autoload-dump');
        // The mutation the dump must see. `generated/` is a real directory in
        // the fixture holding one class; composer.json never mentions it.
        $root = $this->composer->getPackage();
        $root->setAutoload(['psr-4' => ['App\\Generated\\' => 'generated/']]);
        file_put_contents($this->cwd() . '/EVIDENCE-pre.txt', "root-autoload-set\n");
    }

    public function onPost($event): void
    {
        $this->note('post-autoload-dump');
        // Proves the ORDER: by the time this fires the files are on disk.
        $written = is_file($this->cwd() . '/vendor/composer/autoload_psr4.php') ? 'yes' : 'no';
        file_put_contents($this->cwd() . '/EVIDENCE-post.txt', "autoloader-written=$written\n");
    }

    public function onInstalled($event): void
    {
        $this->note('post-install-cmd');
        $this->recordInstallPath('EVIDENCE-install.txt');
    }

    public function onUpdated($event): void
    {
        $this->note('post-update-cmd');
        $this->recordInstallPath('EVIDENCE-update.txt');
    }

    private function recordInstallPath(string $file): void
    {
        $local = $this->composer->getRepositoryManager()->getLocalRepository();
        $package = $local->findPackage('acme/hello', '*');
        $where = $package === null
            ? 'not-installed'
            : $this->composer->getInstallationManager()->getInstallPath($package);
        // Relative to the project, or the row would carry a temp directory.
        $where = str_replace($this->cwd() . '/', '', (string) $where);
        file_put_contents($this->cwd() . '/' . $file, "installPath=$where\n");
    }

    private function note(string $what): void
    {
        file_put_contents($this->cwd() . '/EVENTS.txt', $what . "\n", FILE_APPEND);
    }

    private function cwd(): string
    {
        return getcwd();
    }
}
