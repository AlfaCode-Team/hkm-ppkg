<?php

declare(strict_types=1);

namespace Composer\Package;

/// A package installed under an aliased version.
///
/// `dealerdirect/phpcodesniffer-composer-installer` and
/// `cweagans/composer-patches` both unwrap this to reach the real package, so
/// `getAliasOf()` is the member that matters.
class AliasPackage extends CompletePackage
{
    public function __construct(private PackageInterface $aliasOf, array $data)
    {
        parent::__construct($data);
    }

    public function getAliasOf(): PackageInterface
    {
        return $this->aliasOf;
    }

    public function isDev(): bool
    {
        return true;
    }

    public function getPrettyVersion(): string
    {
        return $this->s2('pretty-alias', parent::getPrettyVersion());
    }

    private function s2(string $key, string $default): string
    {
        $v = $this->ppkgData()[$key] ?? null;
        return \is_string($v) ? $v : $default;
    }
}
