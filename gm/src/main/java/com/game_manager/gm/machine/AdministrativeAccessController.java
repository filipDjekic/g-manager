package com.game_manager.gm.machine;

import com.game_manager.gm.machine.AdministrativeAccessService.*;
import jakarta.validation.Valid;
import java.util.UUID;
import lombok.RequiredArgsConstructor;
import org.springframework.http.HttpStatus;
import org.springframework.security.access.prepost.PreAuthorize;
import org.springframework.web.bind.annotation.*;

@RestController
@RequiredArgsConstructor
public class AdministrativeAccessController {
    private final AdministrativeAccessService access;

    @GetMapping("/api/v1/stations/{stationId}/administrative-access")
    @PreAuthorize("hasAuthority('STATION_READ')")
    public Panel status(@PathVariable UUID stationId) { return access.panel(stationId); }

    @PostMapping("/api/v1/stations/{stationId}/administrative-access")
    @PreAuthorize("hasAuthority('STATION_ADMIN_ACCESS')")
    public Details grant(@PathVariable UUID stationId, @Valid @RequestBody Grant grant) { return access.grant(stationId, grant); }

    @DeleteMapping("/api/v1/stations/{stationId}/administrative-access/{accessId}")
    @PreAuthorize("hasAuthority('STATION_ADMIN_ACCESS')")
    @ResponseStatus(HttpStatus.NO_CONTENT)
    public void revoke(@PathVariable UUID stationId, @PathVariable UUID accessId) { access.revoke(stationId, accessId); }

    @PutMapping("/api/v1/stations/{stationId}/administrative-scope/{administratorId}")
    @PreAuthorize("hasRole('OWNER')")
    @ResponseStatus(HttpStatus.NO_CONTENT)
    public void scope(@PathVariable UUID stationId, @PathVariable UUID administratorId, @RequestBody boolean enabled) {
        access.setScope(stationId, administratorId, enabled);
    }

    @PostMapping("/api/v1/machine/administrative-access/login")
    @ResponseStatus(HttpStatus.NO_CONTENT)
    public void login(@Valid @RequestBody Login login) { access.login(login); }

    @PostMapping("/api/v1/machine/administrative-access/operation")
    public boolean operate(@Valid @RequestBody Operation operation) { return access.operate(operation); }

    @PostMapping("/api/v1/machine/administrative-access/simulation-ended")
    @ResponseStatus(HttpStatus.NO_CONTENT)
    public void endSimulation(@Valid @RequestBody LockConfirmation confirmation) { access.finish(confirmation, true); }

    @PostMapping("/api/v1/machine/administrative-access/lock-ack")
    @ResponseStatus(HttpStatus.NO_CONTENT)
    public void lockAck(@Valid @RequestBody LockConfirmation confirmation) { access.finish(confirmation, false); }
}
