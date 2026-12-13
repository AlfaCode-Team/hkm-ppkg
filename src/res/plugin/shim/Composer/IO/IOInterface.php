<?php

declare(strict_types=1);

namespace Composer\IO;

use Composer\Config;

/// Composer's IO contract, reproduced from its declaration.
///
/// ONE DECLARED DIVERGENCE: composer's own `IOInterface extends
/// \Psr\Log\LoggerInterface`. This one does not, because ppkg cannot assume
/// psr/log is installed in the project it is operating on, and an interface
/// that extends a missing interface is a fatal error at load time rather than
/// a reported gap. The concrete `PpkgIO` still implements all nine PSR-3
/// methods, so every CALL a plugin makes works; what differs is that
/// `$io instanceof \Psr\Log\LoggerInterface` is false here and true under
/// composer. `ppkg compat` reports that, and `preflight.php` treats an
/// `instanceof` against `LoggerInterface` as a reason to refuse the plugin.
interface IOInterface
{
    public const QUIET = 1;
    public const NORMAL = 2;
    public const VERBOSE = 4;
    public const VERY_VERBOSE = 8;
    public const DEBUG = 16;

    public function isInteractive();

    public function isVerbose();

    public function isVeryVerbose();

    public function isDebug();

    public function isDecorated();

    public function write($messages, bool $newline = true, int $verbosity = self::NORMAL);

    public function writeError($messages, bool $newline = true, int $verbosity = self::NORMAL);

    public function writeRaw($messages, bool $newline = true, int $verbosity = self::NORMAL);

    public function writeErrorRaw($messages, bool $newline = true, int $verbosity = self::NORMAL);

    public function overwrite($messages, bool $newline = true, ?int $size = null, int $verbosity = self::NORMAL);

    public function overwriteError($messages, bool $newline = true, ?int $size = null, int $verbosity = self::NORMAL);

    public function ask(string $question, $default = null);

    public function askConfirmation(string $question, bool $default = true);

    public function askAndValidate(string $question, callable $validator, ?int $attempts = null, $default = null);

    public function askAndHideAnswer(string $question);

    public function select(string $question, array $choices, $default, $attempts = false, string $errorMessage = 'Value "%s" is invalid', bool $multiselect = false);

    public function getAuthentications();

    public function hasAuthentication(string $repositoryName);

    public function getAuthentication(string $repositoryName);

    public function setAuthentication(string $repositoryName, string $username, ?string $password = null);

    public function loadConfiguration(Config $config);
}
