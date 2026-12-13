<?php

declare(strict_types=1);

namespace Composer\EventDispatcher;

use Ppkg\UnsupportedApi;

/// The subscriber registry.
///
/// ppkg's host owns dispatch — it decides which events it actually raises and
/// reports the ones a plugin subscribed to that it does not. So this object
/// RECORDS subscriptions and does not dispatch: a plugin calling `dispatch()`
/// itself would raise an event out of band, outside the ordering ppkg
/// guarantees, and nothing has measured what that does.
class EventDispatcher
{
    /** @var array<string, list<array{subscriber: object, method: string, priority: int}>> */
    private array $listeners = [];

    public function addSubscriber(EventSubscriberInterface $subscriber): void
    {
        foreach ($subscriber::getSubscribedEvents() as $eventName => $params) {
            if (\is_string($params)) {
                $this->add($eventName, $subscriber, $params, 0);
                continue;
            }
            if (\is_array($params) && isset($params[0]) && \is_string($params[0])) {
                $this->add($eventName, $subscriber, $params[0], (int) ($params[1] ?? 0));
                continue;
            }
            if (\is_array($params)) {
                foreach ($params as $listener) {
                    if (\is_string($listener)) {
                        $this->add($eventName, $subscriber, $listener, 0);
                    } elseif (\is_array($listener) && isset($listener[0])) {
                        $this->add($eventName, $subscriber, (string) $listener[0], (int) ($listener[1] ?? 0));
                    }
                }
            }
        }
    }

    private function add(string $eventName, object $subscriber, string $method, int $priority): void
    {
        $this->listeners[$eventName][] = [
            'subscriber' => $subscriber,
            'method' => $method,
            'priority' => $priority,
        ];
    }

    /// Every event name any plugin subscribed to.
    ///
    /// The host reports the ones ppkg does not raise, which is how a plugin
    /// that silently never runs becomes visible instead of looking fine.
    public function subscribedEventNames(): array
    {
        return array_keys($this->listeners);
    }

    /// Listeners for one event, highest priority first.
    ///
    /// composer sorts descending by priority and keeps registration order
    /// within a priority, which `usort` would not guarantee — so the sort is
    /// stabilised explicitly by carrying the original index.
    public function listenersFor(string $eventName): array
    {
        $rows = $this->listeners[$eventName] ?? [];
        $indexed = [];
        foreach ($rows as $i => $row) {
            $indexed[] = [$row, $i];
        }
        usort($indexed, static function (array $a, array $b): int {
            return $b[0]['priority'] <=> $a[0]['priority'] ?: $a[1] <=> $b[1];
        });
        return array_map(static fn (array $pair): array => $pair[0], $indexed);
    }

    public function hasEventListeners(Event $event): bool
    {
        return \count($this->listeners[$event->getName()] ?? []) > 0;
    }

    public function dispatch(?string $eventName, ?Event $event = null)
    {
        throw new UnsupportedApi(
            'Composer\\EventDispatcher\\EventDispatcher::dispatch()',
            'ppkg\'s host decides which events are raised and in what order; a plugin dispatching one itself would run outside that order.'
        );
    }

    public function dispatchScript(string $eventName, bool $devMode = false, array $additionalArgs = [], array $flags = [])
    {
        throw new UnsupportedApi('Composer\\EventDispatcher\\EventDispatcher::dispatchScript()');
    }
}
