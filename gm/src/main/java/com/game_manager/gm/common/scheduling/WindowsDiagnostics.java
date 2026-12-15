package com.game_manager.gm.common.scheduling;

import jakarta.persistence.Column;
import jakarta.persistence.Embeddable;
import jakarta.validation.constraints.PositiveOrZero;
import jakarta.validation.constraints.Size;

@Embeddable
public record WindowsDiagnostics(
        @Size(max=60) @Column(name="windows_version", length=60) String version,
        @Size(max=60) @Column(name="windows_edition", length=60) String edition,
        @Size(max=20) @Column(name="windows_architecture", length=20) String architecture,
        @PositiveOrZero @Column(name="windows_build") Integer build,
        @PositiveOrZero @Column(name="windows_revision") Integer revision,
        @Size(max=32) @Column(name="windows_provider", length=32) String provider,
        @Size(max=24) @Column(name="windows_verification", length=24) String verification,
        @Size(max=24) @Column(name="windows_recovery", length=24) String recovery,
        @Size(max=500) @Column(name="windows_limitation", length=500) String limitation) {}
