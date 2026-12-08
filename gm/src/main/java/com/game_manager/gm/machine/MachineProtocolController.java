package com.game_manager.gm.machine;
import com.game_manager.gm.common.dto.PageResponse;
import com.game_manager.gm.order.OrderStatus;
import com.game_manager.gm.order.dto.StationOrderHistoryResponse;
import com.game_manager.gm.machine.dto.MachineDtos.*;import jakarta.validation.Valid;import java.util.*;import lombok.RequiredArgsConstructor;import org.springframework.http.*;import org.springframework.web.bind.annotation.*;
@RestController @RequestMapping("/api/v1/machine") @RequiredArgsConstructor public class MachineProtocolController {private final MachineProtocolService service;private final StationConfigurationService configuration;private final StationLeaseService leases;private final StationEnforcementProjectionService enforcement;private final MachinePrincipalProvider principal;private final MachineProtocolObservability metrics;
 @PostMapping("/enroll")public ResponseEntity<EnrollResponse> enroll(@Valid@RequestBody EnrollRequest r){try{return ResponseEntity.status(HttpStatus.CREATED).body(service.enroll(r));}catch(RuntimeException failure){metrics.enrollmentFailed();throw failure;}}
 @PostMapping("/auth/challenge")public ChallengeResponse challenge(@Valid@RequestBody ChallengeRequest r){return service.challenge(r);}
 @PostMapping("/auth/token")public MachineTokenResponse token(@Valid@RequestBody TokenRequest r){return service.token(r);}
 @org.springframework.transaction.annotation.Transactional(isolation=org.springframework.transaction.annotation.Isolation.READ_COMMITTED)
 @PostMapping("/heartbeat")@ResponseStatus(HttpStatus.NO_CONTENT)public void heartbeat(@Valid@RequestBody HeartbeatRequest r){if((r.enforcementStatus()==StationEnforcementStatus.DEV_READY || r.enforcementStatus()==StationEnforcementStatus.DEV_ACTIVE) && !"DEVELOPMENT".equals(r.installationStatus()))throw new com.game_manager.gm.common.error.ApplicationException(HttpStatus.CONFLICT,"Simulated readiness requires a Development Client");service.heartbeat(r);enforcement.heartbeat(principal.require(),r.enforcementStatus(),r.sessionId(),r.leaseId(),r.configurationVersion()==null?0:r.configurationVersion(),r.lastCommandSequence());}
 @GetMapping("/snapshot")public MachineSnapshotResponse snapshot(){return service.snapshot();}
 @GetMapping("/commands")public List<MachineCommandResponse> commands(@RequestParam(defaultValue="0")long afterSequence){return service.poll(afterSequence);}
 @PostMapping("/commands/{sequence}/ack")public CommandAckResponse ack(@PathVariable long sequence){return service.acknowledge(sequence);}
 @PostMapping("/session-login")public SessionLoginResponse sessionLogin(@Valid@RequestBody SessionLoginRequest r){return service.sessionLogin(r);}
 @PostMapping("/session-logout")@ResponseStatus(HttpStatus.NO_CONTENT)public void sessionLogout(@Valid@RequestBody SessionLogoutRequest r){service.sessionLogout(r);}
 @GetMapping("/order-products")
 public List<OrderProduct> orderProducts(@RequestParam UUID sessionId) {
  return service.orderProducts(sessionId);
 }
 @GetMapping("/orders")
 public PageResponse<StationOrderHistoryResponse> orderHistory(@RequestParam UUID sessionId,
         @RequestParam(required = false) List<OrderStatus> status,
         @RequestParam(defaultValue = "0") int page, @RequestParam(defaultValue = "8") int size) {
  return service.orderHistory(sessionId, status, page, size);
 }
 @PostMapping("/orders")
 @ResponseStatus(HttpStatus.CREATED)
 public StationOrderReceipt order(@Valid @RequestBody StationOrderRequest request) {
  return service.order(request);
 }
 @GetMapping("/configuration")public com.game_manager.gm.machine.dto.StationPolicyDtos.SignedStationPolicy configuration(){return configuration.current();}
 @GetMapping("/lease")public SignedSessionLease lease(@RequestParam(required=false) UUID runtimeId,@RequestParam(required=false) UUID administrativeAccessId){return leases.lease(runtimeId,administrativeAccessId);}
 @PostMapping("/enforcement/lock-ack")public LockAckResponse lockAck(@Valid@RequestBody LockAckRequest request){return leases.lockAck(request);}
}
