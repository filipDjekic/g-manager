package com.game_manager.gm.resource;

public enum ResourceType {
    GAMING_PC, PLAYSTATION, SIMULATOR, VIP_ROOM, OTHER;

    public boolean isGaming() {
        return this == GAMING_PC || this == PLAYSTATION || this == SIMULATOR;
    }
}
