from .ark import ArkAdapter
from .base import GameAdapter, NotSupported
from .conan import ConanAdapter
from .fs25 import FS25Adapter
from .palworld import PalworldAdapter
from .rust import RustAdapter
from .valheim import ValheimAdapter

ADAPTERS: dict[str, GameAdapter] = {a.id: a for a in (
    PalworldAdapter(), ArkAdapter(), ConanAdapter(), RustAdapter(), FS25Adapter(), ValheimAdapter())}


def adapter(game: str) -> GameAdapter:
    try:
        return ADAPTERS[game]
    except KeyError:
        raise KeyError(f"Jeu inconnu : {game}") from None


__all__ = ["ADAPTERS", "adapter", "GameAdapter", "NotSupported"]
