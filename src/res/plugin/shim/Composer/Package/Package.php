<?php

declare(strict_types=1);

namespace Composer\Package;

use Composer\Repository\RepositoryInterface;
use Composer\Semver\VersionParser;
use Ppkg\UnsupportedApi;

/// A package, filled from the state document ppkg wrote before this process
/// started.
///
/// Every value here came out of ppkg's own lock and installed set, so a getter
/// either answers from recorded data or throws. There is no third behaviour:
/// returning a plausible default for something ppkg does not track is how a
/// plugin ends up writing to the wrong path and reporting success.
class Package implements CompletePackageInterface
{
    protected int $id = -1;
    protected ?RepositoryInterface $repository = null;
    protected ?string $installationSource = null;
    protected array $transportOptions = [];

    /// @param array<string, mixed> $data one entry of the state document's `packages`
    public function __construct(protected array $data)
    {
    }

    /// The raw state entry, for the installation manager's path lookup.
    public function ppkgData(): array
    {
        return $this->data;
    }

    private function s(string $key, ?string $default = null): ?string
    {
        $v = $this->data[$key] ?? null;
        return \is_string($v) ? $v : $default;
    }

    private function a(string $key): array
    {
        $v = $this->data[$key] ?? null;
        return \is_array($v) ? $v : [];
    }

    /// Turn `{"name": "^1.0"}` from the state document into `Link` objects.
    private function links(string $key, string $description): array
    {
        $out = [];
        $parser = VersionParser::shared();
        foreach ($this->a($key) as $target => $constraint) {
            $pretty = (string) $constraint;
            $out[$target] = new Link(
                $this->getName(),
                (string) $target,
                $parser->parseConstraints($pretty),
                $description,
                $pretty
            );
        }
        return $out;
    }

    public function getName(): string
    {
        return strtolower($this->s('name', ''));
    }

    public function getPrettyName(): string
    {
        return $this->s('name', '');
    }

    public function getNames(bool $provides = true): array
    {
        $names = [$this->getName() => $this->getName()];
        if ($provides) {
            foreach ($this->a('provide') as $target => $_) {
                $names[strtolower((string) $target)] = strtolower((string) $target);
            }
            foreach ($this->a('replace') as $target => $_) {
                $names[strtolower((string) $target)] = strtolower((string) $target);
            }
        }
        return $names;
    }

    public function setId(int $id): void
    {
        $this->id = $id;
    }

    public function getId(): int
    {
        return $this->id;
    }

    public function isDev(): bool
    {
        return $this->getStability() === 'dev';
    }

    public function getType(): string
    {
        return $this->s('type', 'library');
    }

    public function getTargetDir(): ?string
    {
        return $this->s('target-dir');
    }

    public function getExtra(): array
    {
        return $this->a('extra');
    }

    public function setInstallationSource(?string $type): void
    {
        $this->installationSource = $type;
    }

    public function getInstallationSource(): ?string
    {
        return $this->installationSource;
    }

    public function getSourceType(): ?string
    {
        return $this->s('source-type');
    }

    public function getSourceUrl(): ?string
    {
        return $this->s('source-url');
    }

    public function getSourceUrls(): array
    {
        $u = $this->getSourceUrl();
        return $u === null ? [] : [$u];
    }

    public function getSourceReference(): ?string
    {
        return $this->s('source-reference');
    }

    public function getSourceMirrors(): ?array
    {
        return null;
    }

    public function setSourceMirrors(?array $mirrors): void
    {
        throw new UnsupportedApi(static::class . '::setSourceMirrors()', 'ppkg resolves mirrors itself and does not accept a plugin\'s list.');
    }

    public function getDistType(): ?string
    {
        return $this->s('dist-type');
    }

    public function getDistUrl(): ?string
    {
        return $this->s('dist-url');
    }

    public function getDistUrls(): array
    {
        $u = $this->getDistUrl();
        return $u === null ? [] : [$u];
    }

    public function getDistReference(): ?string
    {
        return $this->s('dist-reference');
    }

    public function getDistSha1Checksum(): ?string
    {
        return $this->s('dist-shasum');
    }

    public function getDistMirrors(): ?array
    {
        return null;
    }

    public function setDistMirrors(?array $mirrors): void
    {
        throw new UnsupportedApi(static::class . '::setDistMirrors()', 'ppkg resolves mirrors itself and does not accept a plugin\'s list.');
    }

    public function getVersion(): string
    {
        return $this->s('version', '');
    }

    public function getPrettyVersion(): string
    {
        return $this->s('pretty-version', $this->getVersion());
    }

    public function getFullPrettyVersion(bool $truncate = true, int $displayMode = self::DISPLAY_SOURCE_REF_IF_DEV): string
    {
        if ($displayMode === self::DISPLAY_SOURCE_REF_IF_DEV && !$this->isDev()) {
            return $this->getPrettyVersion();
        }
        $ref = $displayMode === self::DISPLAY_DIST_REF ? $this->getDistReference() : $this->getSourceReference();
        if ($ref === null) {
            return $this->getPrettyVersion();
        }
        if ($truncate && \strlen($ref) === 40 && $this->getSourceType() !== 'svn') {
            $ref = substr($ref, 0, 7);
        }
        return $this->getPrettyVersion() . ' ' . $ref;
    }

    public function getReleaseDate(): ?\DateTimeInterface
    {
        $t = $this->s('time');
        if ($t === null || $t === '') {
            return null;
        }
        try {
            return new \DateTimeImmutable($t, new \DateTimeZone('UTC'));
        } catch (\Exception) {
            return null;
        }
    }

    public function getPublishedDate(): ?\DateTimeImmutable
    {
        $d = $this->getReleaseDate();
        return $d instanceof \DateTimeImmutable ? $d : null;
    }

    public function getStability(): string
    {
        return $this->s('stability', 'stable');
    }

    public function getRequires(): array
    {
        return $this->links('require', Link::TYPE_REQUIRE);
    }

    public function getConflicts(): array
    {
        return $this->links('conflict', Link::TYPE_CONFLICT);
    }

    public function getProvides(): array
    {
        return $this->links('provide', Link::TYPE_PROVIDE);
    }

    public function getReplaces(): array
    {
        return $this->links('replace', Link::TYPE_REPLACE);
    }

    public function getDevRequires(): array
    {
        return $this->links('require-dev', Link::TYPE_DEV_REQUIRE);
    }

    public function getSuggests(): array
    {
        return $this->a('suggest');
    }

    public function getAutoload(): array
    {
        return $this->a('autoload');
    }

    public function getDevAutoload(): array
    {
        return $this->a('autoload-dev');
    }

    public function getIncludePaths(): array
    {
        return $this->a('include-path');
    }

    public function getPhpExt(): ?array
    {
        $v = $this->data['php-ext'] ?? null;
        return \is_array($v) ? $v : null;
    }

    public function setRepository(RepositoryInterface $repository): void
    {
        $this->repository = $repository;
    }

    public function getRepository(): ?RepositoryInterface
    {
        return $this->repository;
    }

    public function getBinaries(): array
    {
        return $this->a('bin');
    }

    public function getUniqueName(): string
    {
        return $this->getName() . '-' . $this->getVersion();
    }

    public function getNotificationUrl(): ?string
    {
        return $this->s('notification-url');
    }

    public function __toString(): string
    {
        return $this->getUniqueName();
    }

    public function getPrettyString(): string
    {
        return $this->getPrettyName() . ' ' . $this->getPrettyVersion();
    }

    public function isDefaultBranch(): bool
    {
        return (bool) ($this->data['default-branch'] ?? false);
    }

    public function getTransportOptions(): array
    {
        return $this->transportOptions;
    }

    public function setTransportOptions(array $options): void
    {
        $this->transportOptions = $options;
    }

    // ── mutators ppkg does not accept ────────────────────────────────────────
    //
    // ppkg's tree is already placed when a plugin runs, so changing where a
    // package came FROM cannot take effect. Accepting the call and ignoring it
    // is the "parsed is not honoured" failure the project's rules name as the
    // worst state there is, so each one throws with its own name in it.

    public function setSourceReference(?string $reference): void
    {
        throw new UnsupportedApi(static::class . '::setSourceReference()', 'The tree is already placed when plugins run, so changing a reference here cannot take effect.');
    }

    public function setDistUrl(?string $url): void
    {
        throw new UnsupportedApi(static::class . '::setDistUrl()', 'The tree is already placed when plugins run, so changing a dist URL here cannot take effect.');
    }

    public function setDistType(?string $type): void
    {
        throw new UnsupportedApi(static::class . '::setDistType()', 'The tree is already placed when plugins run, so changing a dist type here cannot take effect.');
    }

    public function setDistReference(?string $reference): void
    {
        throw new UnsupportedApi(static::class . '::setDistReference()', 'The tree is already placed when plugins run, so changing a reference here cannot take effect.');
    }

    public function setSourceDistReferences(string $reference): void
    {
        throw new UnsupportedApi(static::class . '::setSourceDistReferences()', 'The tree is already placed when plugins run, so changing a reference here cannot take effect.');
    }

    // ── CompletePackageInterface ─────────────────────────────────────────────

    public function getScripts(): array
    {
        return $this->a('scripts');
    }

    public function setScripts(array $scripts): void
    {
        $this->data['scripts'] = $scripts;
    }

    public function getRepositories(): array
    {
        return $this->a('repositories');
    }

    public function setRepositories(array $repositories): void
    {
        $this->data['repositories'] = $repositories;
    }

    public function getLicense(): array
    {
        $v = $this->data['license'] ?? [];
        return \is_array($v) ? $v : [(string) $v];
    }

    public function setLicense(array $license): void
    {
        $this->data['license'] = $license;
    }

    public function getKeywords(): array
    {
        return $this->a('keywords');
    }

    public function setKeywords(array $keywords): void
    {
        $this->data['keywords'] = $keywords;
    }

    public function getDescription(): ?string
    {
        return $this->s('description');
    }

    public function setDescription(string $description): void
    {
        $this->data['description'] = $description;
    }

    public function getHomepage(): ?string
    {
        return $this->s('homepage');
    }

    public function setHomepage(string $homepage): void
    {
        $this->data['homepage'] = $homepage;
    }

    public function getAuthors(): array
    {
        return $this->a('authors');
    }

    public function setAuthors(array $authors): void
    {
        $this->data['authors'] = $authors;
    }

    public function getSupport(): array
    {
        return $this->a('support');
    }

    public function setSupport(array $support): void
    {
        $this->data['support'] = $support;
    }

    public function getFunding(): array
    {
        return $this->a('funding');
    }

    public function setFunding(array $funding): void
    {
        $this->data['funding'] = $funding;
    }

    public function isAbandoned(): bool
    {
        return (bool) ($this->data['abandoned'] ?? false);
    }

    public function getReplacementPackage(): ?string
    {
        $v = $this->data['abandoned'] ?? null;
        return \is_string($v) ? $v : null;
    }

    public function setAbandoned($abandoned): void
    {
        $this->data['abandoned'] = $abandoned;
    }

    public function getArchiveName(): ?string
    {
        return $this->s('archive-name');
    }

    public function setArchiveName(string $name): void
    {
        $this->data['archive-name'] = $name;
    }

    public function getArchiveExcludes(): array
    {
        return $this->a('archive-excludes');
    }

    public function setArchiveExcludes(array $excludes): void
    {
        $this->data['archive-excludes'] = $excludes;
    }
}
