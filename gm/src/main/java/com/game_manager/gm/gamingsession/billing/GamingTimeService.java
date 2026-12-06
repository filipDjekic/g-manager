package com.game_manager.gm.gamingsession.billing;

import com.fasterxml.jackson.annotation.JsonAnySetter;
import com.game_manager.gm.audit.*;
import com.game_manager.gm.common.error.ApplicationException;
import com.game_manager.gm.common.security.*;
import com.game_manager.gm.events.*;
import com.game_manager.gm.gamingsession.*;
import com.game_manager.gm.gamingsession.command.*;
import com.game_manager.gm.gamingsession.dto.GamingSessionResponse;
import com.game_manager.gm.resource.*;
import com.game_manager.gm.reservation.*;
import com.game_manager.gm.station.*;
import com.game_manager.gm.user.*;
import com.game_manager.gm.workinghours.WorkingHoursService;
import io.swagger.v3.oas.annotations.media.Schema;
import jakarta.validation.constraints.*;
import java.math.*;
import java.sql.Timestamp;
import java.time.*;
import java.util.*;
import lombok.RequiredArgsConstructor;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.http.HttpStatus;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.security.access.prepost.PreAuthorize;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.*;

/** Lock order: customer, station, session, account. The ledger and balance commit together. */
@Service @RequiredArgsConstructor
public class GamingTimeService {
    private final JdbcTemplate jdbc;
    private final UserRepository users;
    private final MachineStationIdentity machinePrincipal;
    private final GamingSessionRepository sessions;
    private final ResourceManagementService resources;
    private final PhysicalResourceRepository physicalResources;
    private final GamingSessionLocationPolicy scope;
    private final StationReadinessService readiness;
    private final StationPreparationService preparation;
    private final ReservationRepository reservations;
    private final WorkingHoursService hours;
    private final StationCommandWriter commands;
    private final CurrentUserProvider current;
    private final AuditWriter audit;
    private final OutboxWriter outbox;
    private final jakarta.persistence.EntityManager em;
    private final Clock clock;
    private final GamingReservationLifecycle reservationLifecycle;
    private final com.game_manager.gm.common.config.GamingSessionProperties sessionProperties;
    @Value("${app.gaming-client.lease-duration-seconds:30}") private long leaseSeconds=30;
    @Value("${app.gaming-session.login-timeout-seconds:300}") private long loginSeconds=300;

    @Schema(description = "Records a cash payment for gaming time", additionalProperties = Schema.AdditionalPropertiesValue.FALSE)
    public record Grant(@NotNull @DecimalMin("30") @DecimalMax("5256000") @Digits(integer=7,fraction=0) BigDecimal minutes,
                        @NotNull @PositiveOrZero Long priceVersion) {
        @JsonAnySetter
        public void rejectUnknownField(String name, Object value) {
            throw new IllegalArgumentException("Unexpected field in time purchase");
        }
    }
    public record TimePrice(@DecimalMin("0.01") @Digits(integer=10,fraction=2) BigDecimal pricePerMinute,
                            @NotNull @PositiveOrZero Long version) {}
    public record Assignment(@NotNull UUID customerId,@NotNull UUID resourceId,UUID reservationId) {}

    public record AccessRequest(UUID customerId, UUID resourceId, UUID reservationId, UUID sessionId,
                                @Positive Integer minutes) {}
    public record AccessConfirmation(@NotNull @jakarta.validation.Valid AccessRequest access,
                                     @NotBlank @Size(max=64) String quote, boolean cashReceived) {
        @JsonAnySetter
        public void rejectUnknownField(String name, Object value) {
            throw new IllegalArgumentException("Unexpected field in access confirmation");
        }
    }
    public record AccessQuote(String token, String customerName, String resourceName, String locationName, String areaName,
                              Instant reservationStart, Instant reservationEnd, Instant accessUntil,
                              long requiredMinutes, long balanceSeconds, long shortfallMinutes, long purchaseMinutes,
                              BigDecimal pricePerMinute, BigDecimal total, boolean ready, String reason) {}

    private record AccessTerms(AccessQuote quote, User customer, PhysicalResource resource, Reservation booking,
                               GamingSession session, Instant now, Instant stationLimit, TimePrice price) {}


    @Transactional(readOnly=true) @PreAuthorize("hasAuthority('GAMING_PAYMENT_RECORD')")
    public TimePrice price() { return readPrice(false); }

    @Transactional @PreAuthorize("hasAnyRole('OWNER','ADMIN')")
    public TimePrice savePrice(TimePrice request) {
        var actor=current.requireCurrentUser();requireStaff(actor,Permission.GAMING_FINANCE_MANAGE);
        if(request.pricePerMinute()==null || request.pricePerMinute().signum()<=0 || request.version()==null)
            throw fail(HttpStatus.BAD_REQUEST,"Enter a positive gaming minute price");
        BigDecimal amount;
        try { amount=request.pricePerMinute().setScale(2,RoundingMode.UNNECESSARY); }
        catch(ArithmeticException e){throw fail(HttpStatus.BAD_REQUEST,"RSD must have at most two decimal places");}
        if(amount.precision()>12)throw fail(HttpStatus.BAD_REQUEST,"Gaming minute price is too large");
        var before=readPrice(true);
        if(!before.version().equals(request.version()))throw fail(HttpStatus.CONFLICT,"Gaming price changed; refresh settings");
        jdbc.update("UPDATE gaming_time_price SET minute_price=?,time_price_version=time_price_version+1 WHERE id=1",amount);
        audit.write("GAMING_MINUTE_PRICE_CHANGED","GAMING_POLICY",UUID.nameUUIDFromBytes("gaming-business-policy:1".getBytes(java.nio.charset.StandardCharsets.UTF_8)),null,Map.of("pricePerMinute",amount,"version",before.version()+1),null,AuditVisibility.MANAGEMENT);
        return readPrice(false);
    }

    private TimePrice readPrice(boolean lock) {
        return jdbc.queryForObject("SELECT minute_price,time_price_version FROM gaming_time_price WHERE id=1"+(lock?" FOR UPDATE":""),
                (r,n)->new TimePrice(r.getBigDecimal(1),r.getLong(2)));
    }

    @Transactional(readOnly=true) @PreAuthorize("isAuthenticated()")
    public Map<String,Object> account(UUID customerId) {
        requireAccess(customerId);
        var result=new LinkedHashMap<String,Object>();
        long balance=balance(customerId);
        var active=sessions.findByCustomerIdAndStatus(customerId,GamingSessionStatus.ACTIVE).orElse(null);
        // Display only: outstanding seconds are committed by the runtime under the customer lock.
        if(active!=null && active.getBillingMode()==GamingBillingMode.TIME_BALANCE)
            balance=Math.max(0,balance-unsettled(active,clock.instant(),balance));
        result.put("customerId",customerId);result.put("serverTime",clock.instant());result.put("balanceSeconds",balance);
        result.put("activeSession",active==null?null:GamingSessionResponse.from(active,clock.instant()));
        result.put("consumedSeconds",active==null?0:active.getBilledSeconds()+(active.getBillingMode()==GamingBillingMode.TIME_BALANCE?unsettled(active,clock.instant(),balance(active.getCustomerId())):0));
        result.put("resourceName",active==null?null:physicalResources.findById(active.getResourceId()).map(PhysicalResource::getName).orElse(null));
        result.put("assignments",jdbc.queryForList("SELECT * FROM gaming_station_assignments WHERE customer_id=? AND status='WAITING_FOR_LOGIN' AND expires_at>?",str(customerId),ts(clock.instant())));
        return result;
    }

    @Transactional(readOnly=true) @PreAuthorize("isAuthenticated()")
    public com.game_manager.gm.common.dto.PageResponse<Map<String,Object>> history(UUID id,String kind,int page,int size) {
        requireAccess(id);
        if(!"ledger".equals(kind))requireStaff(current.requireCurrentUser(),Permission.GAMING_PAYMENT_RECORD);
        String sql=switch(kind) {
            case "ledger" -> "SELECT * FROM gaming_time_ledger WHERE customer_id=?";
            case "transactions" -> "SELECT * FROM gaming_financial_operations WHERE customer_id=?";
            case "historical-transactions" -> "SELECT * FROM gaming_history_financial_operations WHERE customer_id=?";
            default -> throw fail(HttpStatus.BAD_REQUEST,"Unknown time history");
        };
        List<Object> args=new ArrayList<>();args.add(str(id));
        var actor=current.requireCurrentUser();
        if(!"ledger".equals(kind) && actor.role()==Role.EMPLOYEE) {
            var assigned=scope.assignedResources(actor);
            sql+=" AND resource_id IN ("+String.join(",",Collections.nCopies(assigned.size(),"?"))+")";
            assigned.forEach(resource->args.add(str(resource)));
        }
        return com.game_manager.gm.common.dto.SqlPages.maps(jdbc,sql,"created_at DESC,id DESC",page,size,args.toArray());
    }

    @Transactional(isolation=Isolation.READ_COMMITTED) @PreAuthorize("hasAuthority('GAMING_PAYMENT_RECORD')")
    public Map<String,Object> grant(UUID customerId,Grant request,String key) {
        var actor=current.requireCurrentUser();requireStaff(actor,Permission.GAMING_PAYMENT_RECORD);
        UUID context=financialContext(actor);
        if(context!=null)scope.requireResourceManagement(actor,context,Permission.GAMING_PAYMENT_RECORD);
        lockCustomer(customerId,true);
        var resource=context==null?null:physicalResources.findById(context).orElseThrow(()->fail(HttpStatus.NOT_FOUND,"Payment location not found"));
        String source="grant:"+actor.id()+":"+customerId+":"+key;
        if(blank(key) || key.length()>255)throw fail(HttpStatus.BAD_REQUEST,"A bounded idempotency key is required");
        if(request.minutes()==null || request.minutes().scale()>0 || request.minutes().compareTo(BigDecimal.valueOf(MIN_PURCHASE_MINUTES))<0 || request.minutes().compareTo(BigDecimal.valueOf(5256000))>0 || request.priceVersion()==null)
            throw fail(HttpStatus.BAD_REQUEST,"Add at least 30 whole minutes and confirm the current price");
        long seconds=Math.multiplyExact(request.minutes().longValueExact(),60);
        if(hasEntry(source)) {
            var original=jdbc.queryForMap("SELECT f.granted_seconds,f.price_version FROM gaming_financial_operations f JOIN gaming_time_ledger l ON l.operation_id=f.id WHERE l.source_key=?",source);
            if(((Number)original.get("granted_seconds")).longValue()!=seconds || original.get("price_version")==null || ((Number)original.get("price_version")).longValue()!=request.priceVersion())
                throw fail(HttpStatus.CONFLICT,"Idempotency-Key was already used with a different purchase");
            return account(customerId);
        }
        GamingSession active=lockActive(customerId);
        var price=readPrice(true);
        if(price.pricePerMinute()==null)throw fail(HttpStatus.CONFLICT,"OWNER/ADMIN must configure the gaming minute price first");
        if(!price.version().equals(request.priceVersion()))throw fail(HttpStatus.CONFLICT,"Gaming price changed; review the new total before confirming payment");
        if(active!=null) settle(active,clock.instant());
        recordGrant(actor, customerId, resource, null, null, request.minutes().longValueExact(), price, source);
        if(active!=null && active.getStatus()==GamingSessionStatus.ACTIVE) refreshEnd(active);
        return account(customerId);
    }

    private static BigDecimal grantAmount(TimePrice price, long minutes) {
        BigDecimal amount = price.pricePerMinute().multiply(BigDecimal.valueOf(minutes)).setScale(2);
        if (amount.precision() > 14) throw fail(HttpStatus.BAD_REQUEST, "Payment amount is too large");
        return amount;
    }

    private void recordGrant(AuthenticatedUser actor, UUID customer, PhysicalResource resource, UUID session,
                             UUID assignment, long minutes, TimePrice price, String source) {
        long seconds = Math.multiplyExact(minutes,60);
        BigDecimal amount = grantAmount(price,minutes);
        UUID operation=UUID.randomUUID();
        jdbc.update("""
                INSERT INTO gaming_financial_operations
                (id,session_id,customer_id,resource_id,location_id,actor_id,kind,method,amount,currency,status,
                 granted_seconds,minute_price,price_version,created_at,assignment_id)
                VALUES(?,?,?,?,?,?,'TIME_GRANT','CASH',?,'RSD','RECORDED',?,?,?,?,?)
                """, str(operation),str(session),str(customer),resource==null?null:str(resource.getId()),
                resource==null?null:str(resources.locationId(resource)),str(actor.id()),amount,seconds,
                price.pricePerMinute(),price.version(),ts(clock.instant()),str(assignment));
        append(customer,session,operation,actor.id(),seconds,"GRANT",null,source);
        audit.write("GAMING_TIME_GRANTED","GAMING_FINANCE",operation,null,
                Map.of("customerId",customer,"amount",amount,"seconds",seconds,"pricePerMinute",price.pricePerMinute(),"method","CASH"),
                null,AuditVisibility.MANAGEMENT);
    }

    @Transactional(isolation=Isolation.READ_COMMITTED)
    @PreAuthorize("hasAnyAuthority('GAMING_SESSION_START','GAMING_SESSION_EXTEND')")
    public AccessQuote quote(AccessRequest request) {
        return accessTerms(current.requireCurrentUser(),request,false).quote();
    }

    @Transactional(isolation=Isolation.READ_COMMITTED)
    @PreAuthorize("hasAnyAuthority('GAMING_SESSION_START','GAMING_SESSION_EXTEND')")
    public Map<String,Object> confirmAccess(AccessConfirmation confirmation) {
        var actor = current.requireCurrentUser();
        var request = confirmation.access();
        var terms = accessTerms(actor,request,true);
        var quote = terms.quote();
        if (!quote.token().equals(confirmation.quote()))
            throw fail(HttpStatus.CONFLICT, "Access quote changed; review the current total and confirm again");
        if (!quote.ready()) throw fail(HttpStatus.CONFLICT,quote.reason());
        if ((quote.purchaseMinutes() > 0) != confirmation.cashReceived())
            throw fail(HttpStatus.UNPROCESSABLE_ENTITY,"Confirm the cash received for the displayed total");

        var session = terms.session();
        UUID operationId = session == null ? UUID.randomUUID() : session.getId();
        if (session != null) settle(session,terms.now());
        Map<String,Object> assignment = null;
        if (session == null) {
            Instant limit = terms.booking() == null
                    ? min(terms.stationLimit(),quote.accessUntil().plusSeconds(Math.max(1,loginSeconds)))
                    : quote.accessUntil();
            assignment = writeAssignment(operationId,actor,terms.customer().getId(),terms.resource().getId(),
                    request.reservationId(),request.minutes(),terms.now(),limit);
        }
        if (quote.purchaseMinutes() > 0) {
            recordGrant(actor,terms.customer().getId(),terms.resource(),session == null ? null : operationId,
                    session == null ? operationId : null,quote.purchaseMinutes(),terms.price(),
                    "access:"+operationId+":"+quote.token());
        }
        if (session == null) return assignment;
        Instant previous = session.getAccessUntil();
        session.setAccessUntil(quote.accessUntil());
        refreshEnd(session);
        audit.write("GAMING_ACCESS_EXTENDED","GAMING_SESSION",session.getId(),Map.of("accessUntil",previous),
                Map.of("accessUntil",session.getAccessUntil()),null,AuditVisibility.MANAGEMENT);
        return Map.of("session",GamingSessionResponse.from(session,terms.now()));
    }

    private AccessTerms accessTerms(AuthenticatedUser actor, AccessRequest request, boolean confirm) {
        boolean extension = request.sessionId() != null;
        Permission permission = extension ? Permission.GAMING_SESSION_EXTEND : Permission.GAMING_SESSION_START;
        requireStaff(actor,permission);
        boolean reserved = request.reservationId() != null;
        if (extension && reserved || (extension || reserved) && (request.customerId() != null || request.resourceId() != null)
                || reserved && request.minutes() != null || !reserved && (request.minutes() == null || request.minutes() < 1)
                || !extension && !reserved && (request.customerId() == null || request.resourceId() == null))
            throw fail(HttpStatus.BAD_REQUEST,"Select a reservation, a session or a customer and station");
        if (reserved) requireStaff(actor,Permission.RESERVATION_CHANGE_STATUS);
        var booking = reserved ? reservations.findById(request.reservationId())
                .orElseThrow(() -> fail(HttpStatus.NOT_FOUND,"Reservation not found")) : null;
        var session = extension ? sessions.findById(request.sessionId())
                .orElseThrow(() -> fail(HttpStatus.NOT_FOUND,"Session not found")) : null;
        UUID customerId = reserved ? booking.getCustomerId() : extension ? session.getCustomerId() : request.customerId();
        UUID stationId = reserved ? booking.getResourceId() : extension ? session.getResourceId() : request.resourceId();
        if (customerId == null || stationId == null)
            throw fail(HttpStatus.CONFLICT,"A registered customer and gaming station are required");
        scope.requireResourceManagement(actor,stationId,permission);
        User customer = lockCustomer(customerId,true);
        PhysicalResource station = resources.lockGamingStation(stationId);
        Instant now = clock.instant().truncatedTo(java.time.temporal.ChronoUnit.MICROS);
        UUID location = resources.locationId(station);
        if (reserved) {
            em.refresh(booking,jakarta.persistence.LockModeType.PESSIMISTIC_WRITE);
            requireBooking(booking,customerId,stationId,location,now,false);
        }
        if (extension) {
            em.refresh(session,jakarta.persistence.LockModeType.PESSIMISTIC_WRITE);
            if (!stationId.equals(session.getResourceId()) || session.getStatus()!=GamingSessionStatus.ACTIVE
                    || session.getBillingMode()!=GamingBillingMode.TIME_BALANCE || session.getMoveTargetId()!=null
                    || !now.isBefore(session.getEndsAt()) || !now.isBefore(session.getMeteredLeaseUntil()))
                throw fail(HttpStatus.CONFLICT,"Session is no longer eligible for extension");
        }
        UUID excludedBooking = reserved ? booking.getId() : extension ? session.getReservationId() : null;
        Instant stationLimit = stationLimit(stationId,location,now,excludedBooking);
        Instant planned = reserved ? booking.getEndTime() : extension
                ? session.getAccessUntil().plusSeconds(request.minutes()*60L) : now.plusSeconds(request.minutes()*60L);
        long rawBalance = balance(customerId);
        long displayedBalance = extension ? rawBalance-unsettled(session,now,rawBalance) : rawBalance;
        long required = remainingSeconds(now,planned);
        long balanceNeeded = extension ? remainingSeconds(session.getLastBilledAt(),planned) : required;
        long shortfallMinutes = minutes(Math.max(0,balanceNeeded-rawBalance));
        long purchase = shortfallMinutes == 0 ? 0 : Math.max(MIN_PURCHASE_MINUTES,shortfallMinutes);
        TimePrice price = readPrice(confirm);
        String reason = accessIssue(reserved,extension,customerId,stationId,now,planned,stationLimit,session);
        if (reason == null && purchase > 0) {
            if (!RolePermissions.has(actor.role(),Permission.GAMING_PAYMENT_RECORD)) reason = "Cash recording is not permitted";
            else if (price.pricePerMinute() == null) reason = "Gaming minute price has not been configured";
        }
        BigDecimal total = purchase == 0 ? BigDecimal.ZERO : price.pricePerMinute()==null ? null : grantAmount(price,purchase);
        var ref = resources.resourceReferences(Set.of(stationId)).get(stationId);
        Object balanceBasis = extension ? session.getLastBilledAt().plusSeconds(rawBalance) : rawBalance;
        String fingerprint = String.join("|",request.toString(),actor.id().toString(),customerId.toString(),stationId.toString(),
                stationLimit.toString(),reserved ? booking.getVersion().toString() : extension ? session.getAccessUntil().toString() : "",
                reserved ? Long.toString(minutes(required)) : "",balanceBasis.toString(),price.version().toString(),
                Long.toString(purchase),Objects.toString(reason,""));
        String token = sha256(fingerprint);
        var quote = new AccessQuote(token,customer.getName(),station.getName(),ref.locationName(),ref.areaName(),
                reserved ? booking.getStartTime() : null,reserved ? booking.getEndTime() : null,planned,
                minutes(required),displayedBalance,shortfallMinutes,purchase,price.pricePerMinute(),total,reason==null,reason);
        return new AccessTerms(quote,customer,station,booking,session,now,stationLimit,price);
    }

    private String accessIssue(boolean reserved, boolean extension, UUID customer, UUID station, Instant now, Instant planned,
                               Instant stationLimit, GamingSession session) {
        Instant start = extension ? session.getStartedAt() : now;
        if (!reserved && planned.isAfter(start.plusSeconds(sessionProperties.maximumDurationMinutes()*60L)))
            return "Requested time exceeds the maximum session duration";
        if (planned.isAfter(stationLimit)) return "Requested time exceeds opening hours or the next reservation";
        if (!extension && occupied(customer,station,now)) return "Customer or station is already assigned or playing";
        try {
            readiness.requireManagedClient(station);
            if (extension) readiness.requireOnlineSessionClient(station);
            else readiness.requireReadyForSession(station);
        } catch (ApplicationException failure) {
            return failure.getMessage();
        }
        return null;
    }

    private static String sha256(String fingerprint) {
        try {
            return HexFormat.of().formatHex(java.security.MessageDigest.getInstance("SHA-256")
                    .digest(fingerprint.getBytes(java.nio.charset.StandardCharsets.UTF_8)));
        } catch (java.security.NoSuchAlgorithmException failure) {
            throw new IllegalStateException(failure);
        }
    }

    private static final int MIN_PURCHASE_MINUTES = 30;
    private static long minutes(long seconds) { return (seconds+59)/60; }
    private static long remainingSeconds(Instant start, Instant end) {
        Duration duration = Duration.between(start,end);
        return duration.isNegative() ? 0 : duration.getSeconds() + (duration.getNano()==0 ? 0 : 1);
    }

    @Transactional(isolation=Isolation.READ_COMMITTED) @PreAuthorize("hasAuthority('GAMING_SESSION_START')")
    public Map<String,Object> assign(Assignment request) {
        var actor=current.requireCurrentUser();requireStaff(actor,Permission.GAMING_SESSION_START);
        scope.requireResourceManagement(actor,request.resourceId(),Permission.GAMING_SESSION_START);
        lockCustomer(request.customerId(),true);
        var resource=resources.lockGamingStation(request.resourceId());
        Instant now=clock.instant();
        long seconds=balance(request.customerId());
        if(seconds<=0)throw fail(HttpStatus.CONFLICT,"Customer has no gaming time");
        if(occupied(request.customerId(),request.resourceId(),now))
            throw fail(HttpStatus.CONFLICT,"Customer or station is already assigned or playing");
        readiness.requireManagedClient(request.resourceId());
        readiness.requireReadyForSession(request.resourceId());
        UUID location = resources.locationId(resource);
        Instant limit = stationLimit(request.resourceId(),location,now,request.reservationId());
        if (request.reservationId()!=null) {
            requireStaff(actor,Permission.RESERVATION_CHANGE_STATUS);
            var booking = lockedBooking(request.reservationId());
            requireBooking(booking,request.customerId(),request.resourceId(),location,now,false);
            Instant end = booking.getEndTime();
            if (end.isAfter(limit) || seconds < remainingSeconds(now,end))
                throw fail(HttpStatus.CONFLICT,"Review the reservation access quote before assigning this station");
            limit=end;
        } else {
            limit=min(limit,now.plusSeconds(Math.min(seconds,sessionProperties.maximumDurationMinutes()*60L)+Math.max(1,loginSeconds)));
        }
        return writeAssignment(UUID.randomUUID(),actor,request.customerId(),request.resourceId(),
                request.reservationId(),null,now,limit);
    }

    private boolean occupied(UUID customer, UUID station, Instant now) {
        return sessions.existsByCustomerIdAndStatus(customer,GamingSessionStatus.ACTIVE)
                || sessions.existsByResourceIdAndStatus(station,GamingSessionStatus.ACTIVE)
                || sessions.existsByMoveTargetIdAndStatus(station,GamingSessionStatus.ACTIVE)
                || jdbc.queryForObject("""
                    SELECT COUNT(*) FROM gaming_station_assignments
                    WHERE status='WAITING_FOR_LOGIN' AND expires_at>? AND (customer_id=? OR resource_id=?)
                    """,Integer.class,ts(now),str(customer),str(station))>0;
    }

    private Map<String,Object> writeAssignment(UUID id, AuthenticatedUser actor, UUID customer, UUID station,
                                               UUID booking, Integer minutes, Instant now, Instant limit) {
        Instant expiry=min(now.plusSeconds(Math.max(1,loginSeconds)),limit);
        jdbc.update("""
                UPDATE gaming_station_assignments SET status='EXPIRED'
                WHERE status='WAITING_FOR_LOGIN' AND expires_at<=? AND (customer_id=? OR resource_id=?)
                """,ts(now),str(customer),str(station));
        jdbc.update("""
                INSERT INTO gaming_station_assignments
                (id,customer_id,resource_id,reservation_id,assigned_by,status,created_at,expires_at,access_until,requested_minutes)
                VALUES(?,?,?,?,?,'WAITING_FOR_LOGIN',?,?,?,?)
                """,str(id),str(customer),str(station),str(booking),str(actor.id()),ts(now),ts(expiry),ts(limit),minutes);
        audit.write("GAMING_STATION_ASSIGNED","GAMING_ASSIGNMENT",id,null,
                Map.of("customerId",customer,"resourceId",station,"expiresAt",expiry,"accessUntil",limit),null,AuditVisibility.MANAGEMENT);
        if (booking != null) audit.write("RESERVATION_STATION_ASSIGNED","RESERVATION",booking,null,
                Map.of("assignmentId",id,"resourceId",station,"expiresAt",expiry),null,AuditVisibility.MANAGEMENT);
        assignmentChanged(id,station,"WAITING_FOR_LOGIN");
        return assignment(id);
    }

    private void assignmentChanged(UUID id, UUID station, String status) {
        outbox.write(DomainEventType.GAMING_ASSIGNMENT_CHANGED,"GAMING_ASSIGNMENT",id,
                Map.of("resourceId",station,"status",status));
    }

    @Transactional(isolation=Isolation.READ_COMMITTED) @PreAuthorize("hasAuthority('GAMING_SESSION_START')")
    public void cancel(UUID id) {
        var ref=assignment(id);UUID customer=UUID.fromString(ref.get("customer_id").toString()),station=UUID.fromString(ref.get("resource_id").toString());
        scope.requireResourceManagement(current.requireCurrentUser(),station,Permission.GAMING_SESSION_START);
        lockCustomer(customer,false);
        resources.lockResource(station);
        if(jdbc.update("UPDATE gaming_station_assignments SET status='CANCELLED' WHERE id=? AND status='WAITING_FOR_LOGIN'",str(id))>0) {
            audit.write("GAMING_ASSIGNMENT_CANCELLED","GAMING_ASSIGNMENT",id,null,Map.of("status","CANCELLED"),null,AuditVisibility.MANAGEMENT);
            assignmentChanged(id,station,"CANCELLED");
        }
    }

    /** Called only after station-bound machine authentication and password validation. */
    @Transactional(isolation=Isolation.READ_COMMITTED)
    public GamingSession activate(UUID customerId,UUID stationId) {
        if(!stationId.equals(machinePrincipal.requireStationId()))throw fail(HttpStatus.FORBIDDEN,"Machine cannot activate another station");
        lockCustomer(customerId,true);resources.lockGamingStation(stationId);Instant now=clock.instant();
        var existing=sessions.findByCustomerIdAndStatus(customerId,GamingSessionStatus.ACTIVE).orElse(null);
        if(existing!=null) {
            if(!stationId.equals(existing.getResourceId()) || existing.getBillingMode()!=GamingBillingMode.TIME_BALANCE)throw fail(HttpStatus.CONFLICT,"Customer is already playing elsewhere");
            em.refresh(existing,jakarta.persistence.LockModeType.PESSIMISTIC_WRITE);settle(existing,now);
            if(existing.getStatus()!=GamingSessionStatus.ACTIVE)throw fail(HttpStatus.CONFLICT,"Session requires a new assignment");
            return existing;
        }
        var rows=jdbc.queryForList("SELECT * FROM gaming_station_assignments WHERE customer_id=? AND resource_id=? AND status='WAITING_FOR_LOGIN' AND expires_at>? FOR UPDATE",str(customerId),str(stationId),ts(now));
        if(rows.isEmpty())throw fail(HttpStatus.CONFLICT,"A valid station assignment is required");
        var a=rows.getFirst();UUID reservation=uuid(a.get("reservation_id"));
        if(sessions.existsByResourceIdAndStatus(stationId,GamingSessionStatus.ACTIVE) || sessions.existsByMoveTargetIdAndStatus(stationId,GamingSessionStatus.ACTIVE))throw fail(HttpStatus.CONFLICT,"Station is occupied");
        readiness.requireManagedClient(stationId);readiness.requireReadyForSession(stationId);
        long seconds=balance(customerId);if(seconds<=0)throw fail(HttpStatus.CONFLICT,"Customer has no gaming time");
        var resource=resources.lockGamingStation(stationId);UUID location=resources.locationId(resource);
        var booking = reservation == null ? null : lockedBooking(reservation);
        if (booking != null) requireBooking(booking,customerId,stationId,location,now,true);
        Instant boundary = min(assignmentLimit(a.get("access_until")),stationLimit(stationId,location,now,reservation));
        if (booking != null) boundary=min(booking.getEndTime(),boundary);
        else {
            long durationSeconds = a.get("requested_minutes") instanceof Number requested
                    ? requested.longValue()*60 : Math.min(seconds,sessionProperties.maximumDurationMinutes()*60L);
            boundary=min(boundary,now.plusSeconds(durationSeconds));
        }
        if (!boundary.isAfter(now)) throw fail(HttpStatus.CONFLICT,"Station access window expired");
        Instant end=min(now.plusSeconds(seconds),boundary);
        GamingSession s=new GamingSession();s.setCustomerId(customerId);s.setResourceId(stationId);s.setLocationId(location);s.setReservationId(reservation);s.setStartedBy(uuid(a.get("assigned_by")));
        s.setStartedAt(now);s.setLastBilledAt(now);s.setEndsAt(end);s.setAccessUntil(boundary);s.setMeteredLeaseUntil(min(now.plusSeconds(leaseSeconds),end));s.setBillingMode(GamingBillingMode.TIME_BALANCE);s.setStatus(GamingSessionStatus.ACTIVE);
        s=sessions.saveAndFlush(s);jdbc.update("UPDATE gaming_station_assignments SET status='ACTIVATED',session_id=? WHERE id=?",str(s.getId()),a.get("id"));
        reservationLifecycle.started(booking,s.getStartedBy(),users.findById(s.getStartedBy()).orElseThrow().getRole());
        preparation.occupied(stationId,s.getId());long sequence=commands.write(s,StationCommandType.SESSION_STARTED);sessions.saveAndFlush(s);
        audit.writeAttributed(s.getStartedBy(), users.findById(s.getStartedBy()).orElseThrow().getRole(),"GAMING_SESSION_ACTIVATED","GAMING_SESSION",s.getId(),null,Map.of("customerId",customerId,"resourceId",stationId,"startedAt",now),null,AuditVisibility.MANAGEMENT);
        outbox.write(DomainEventType.GAMING_SESSION_STARTED,"GAMING_SESSION",s.getId(),Map.of("customerId",customerId,"resourceId",stationId,"locationId",location,"endsAt",end,"commandSequence",sequence));
        return s;
    }

    /** No client timestamp is accepted. An expired signed lease is the offline recovery cutoff. */
    @Transactional(isolation=Isolation.READ_COMMITTED)
    public void tick(UUID id,boolean renew,boolean finish) {
        var ref=sessions.findById(id).orElse(null);if(ref==null || ref.getBillingMode()!=GamingBillingMode.TIME_BALANCE)return;
        lockCustomer(ref.getCustomerId(),false);resources.lockResource(ref.getResourceId());em.refresh(ref,jakarta.persistence.LockModeType.PESSIMISTIC_WRITE);
        if(ref.getStatus()!=GamingSessionStatus.ACTIVE)return;
        settle(ref,clock.instant());
        if(finish && ref.getStatus()==GamingSessionStatus.ACTIVE)close(ref,GamingSessionStatus.TERMINATED,"Customer finished gaming");
        else if(renew && ref.getStatus()==GamingSessionStatus.ACTIVE)ref.setMeteredLeaseUntil(min(clock.instant().plusSeconds(leaseSeconds),ref.getEndsAt()));
        sessions.saveAndFlush(ref);
    }

    @Transactional(isolation=Isolation.READ_COMMITTED)
    public void finishByOperator(UUID id,String reason) {
        tick(id,false,true);
        var s=sessions.findById(id).orElseThrow();
        audit.write("GAMING_SESSION_OPERATOR_END","GAMING_SESSION",id,null,Map.of("status",s.getStatus().name()),reason,AuditVisibility.MANAGEMENT);
    }

    @Transactional(isolation=Isolation.READ_COMMITTED)
    public void recover(UUID id) {
        tick(id,false,false);
        var s=sessions.findById(id).orElse(null);
        if(s!=null && s.getBillingMode()==GamingBillingMode.TIME_BALANCE && s.getStatus()==GamingSessionStatus.ACTIVE)
            close(s,GamingSessionStatus.TERMINATED,"RECOVERY_REQUIRED: Windows Client restarted or lost its active session state");
    }

    /** Caller holds customer, station and session locks. Whole elapsed seconds are charged once. */
    public void settle(GamingSession s,Instant now) {
        if(s.getBillingMode()!=GamingBillingMode.TIME_BALANCE || s.getStatus()!=GamingSessionStatus.ACTIVE)return;
        long available=balance(s.getCustomerId());long delta=unsettled(s,now,available);
        if(delta>0) {
            long total=Math.addExact(s.getBilledSeconds(),delta);
            append(s.getCustomerId(),s.getId(),null,s.getStartedBy(),-delta,"CONSUMPTION",null,"use:"+s.getId()+":"+total);
            s.setBilledSeconds(total);s.setLastBilledAt(s.getLastBilledAt().plusSeconds(delta));
        }
        if(balance(s.getCustomerId())==0 || !now.isBefore(s.getEndsAt()) || !now.isBefore(s.getMeteredLeaseUntil())) {
            boolean recovery=now.isBefore(s.getEndsAt()) && !now.isBefore(s.getMeteredLeaseUntil());
            close(s,recovery?GamingSessionStatus.TERMINATED:GamingSessionStatus.EXPIRED,recovery?"RECOVERY_REQUIRED: signed station lease expired":balance(s.getCustomerId())==0?"Gaming time exhausted":"Station reservation or opening-hours boundary reached");
        }
    }
    private static long unsettled(GamingSession s,Instant now,long balance) {
        Instant cutoff=min(now,min(s.getEndsAt(),s.getMeteredLeaseUntil()));
        return Math.min(balance,Math.max(0,Duration.between(s.getLastBilledAt(),cutoff).getSeconds()));
    }
    private void close(GamingSession s,GamingSessionStatus status,String reason) {
        s.setStatus(status);s.setEndedAt(s.getLastBilledAt());s.setTerminationReason(reason);sessions.saveAndFlush(s);
        long sequence=commands.write(s,StationCommandType.SESSION_TERMINATED);sessions.saveAndFlush(s);
        audit.writeAttributed(s.getStartedBy(),users.findById(s.getStartedBy()).orElseThrow().getRole(),"GAMING_TIME_SESSION_ENDED","GAMING_SESSION",s.getId(),null,Map.of("seconds",s.getBilledSeconds(),"status",status.name()),reason,AuditVisibility.MANAGEMENT);
        reservationLifecycle.ended(s.getReservationId(),s.getStartedBy(),users.findById(s.getStartedBy()).orElseThrow().getRole());
        outbox.write(status==GamingSessionStatus.EXPIRED?DomainEventType.GAMING_SESSION_EXPIRED:DomainEventType.GAMING_SESSION_TERMINATED,"GAMING_SESSION",s.getId(),Map.of("resourceId",s.getResourceId(),"locationId",s.getLocationId(),"endedAt",s.getEndedAt(),"commandSequence",sequence));
    }
    private void refreshEnd(GamingSession s) {
        long balance=balance(s.getCustomerId());
        if(balance==0){close(s,GamingSessionStatus.EXPIRED,"Gaming time exhausted");return;}
        Instant end=min(s.getLastBilledAt().plusSeconds(balance),s.getAccessUntil());
        if (end.equals(s.getEndsAt())) return;
        s.setEndsAt(end);
        s.setMeteredLeaseUntil(min(s.getMeteredLeaseUntil(),end));sessions.saveAndFlush(s);
        long sequence=commands.write(s,StationCommandType.SESSION_EXTENDED);sessions.saveAndFlush(s);
        outbox.write(DomainEventType.GAMING_SESSION_EXTENDED,"GAMING_SESSION",s.getId(),Map.of("resourceId",s.getResourceId(),"locationId",s.getLocationId(),"endsAt",end,"commandSequence",sequence));
    }
    private Instant stationLimit(UUID station,UUID location,Instant now,UUID reservationId) {
        var date=now.atZone(hours.getBusinessZone()).toLocalDate();Instant end=null;
        for(var day:List.of(date.minusDays(1),date)) {
            var window=hours.availabilityWindow(location,day);
            if(window!=null && !now.isBefore(window.open()) && now.isBefore(window.close()) && (end==null || window.close().isAfter(end)))end=window.close();
        }
        if(end==null)throw fail(HttpStatus.CONFLICT,"Location is outside opening hours");
        for(var booking:reservations.findResourceConflictingForUpdate(station,now,end,
                ReservationAvailabilityPolicy.RESOURCE_NON_BLOCKING,reservationId)) {
            if(!booking.getStartTime().isAfter(now))throw fail(HttpStatus.CONFLICT,"Station has a current reservation");
            end=min(end,booking.getStartTime());
        }
        return end;
    }
    private Reservation lockedBooking(UUID id) {
        return reservations.findByIdForUpdate(id).orElseThrow(() -> fail(HttpStatus.CONFLICT,"Reservation not found"));
    }

    private void requireBooking(Reservation booking, UUID customer, UUID station, UUID location,
                                Instant now, boolean activating) {
        if (!customer.equals(booking.getCustomerId()) || !station.equals(booking.getResourceId())
                || !location.equals(booking.getLocationId()) || booking.getStatus()!=ReservationStatus.CONFIRMED
                || now.isBefore(booking.getStartTime()) || !now.isBefore(booking.getEndTime())
                || !activating && now.isAfter(reservationLifecycle.arrivalDeadline(booking)))
            throw fail(HttpStatus.CONFLICT,"Reservation does not authorize access now");
    }

    private static Instant assignmentLimit(Object value) {
        if (value instanceof Timestamp timestamp) return timestamp.toInstant();
        if (value instanceof LocalDateTime date) return date.toInstant(ZoneOffset.UTC);
        throw new IllegalStateException("Unexpected assignment timestamp");
    }

    private GamingSession lockActive(UUID id) {
        var active=sessions.findByCustomerIdAndStatus(id,GamingSessionStatus.ACTIVE).orElse(null);
        if(active!=null){resources.lockResource(active.getResourceId());em.refresh(active,jakarta.persistence.LockModeType.PESSIMISTIC_WRITE);}
        return active;
    }
    private void append(UUID customer,UUID session,UUID op,UUID actor,long delta,String kind,String reason,String source) {
        if(hasEntry(source))return;
        jdbc.update("INSERT INTO gaming_time_accounts(customer_id,balance_seconds) SELECT ?,0 WHERE NOT EXISTS(SELECT 1 FROM gaming_time_accounts WHERE customer_id=?)",str(customer),str(customer));
        long before=jdbc.queryForObject("SELECT balance_seconds FROM gaming_time_accounts WHERE customer_id=? FOR UPDATE",Long.class,str(customer));
        long after=Math.addExact(before,delta);if(after<0)throw fail(HttpStatus.CONFLICT,"Operation would create negative gaming time");
        jdbc.update("UPDATE gaming_time_accounts SET balance_seconds=? WHERE customer_id=?",after,str(customer));
        UUID id=UUID.randomUUID();jdbc.update("INSERT INTO gaming_time_ledger(id,customer_id,session_id,operation_id,actor_id,delta_seconds,balance_after,kind,reason,source_key,created_at) VALUES(?,?,?,?,?,?,?,?,?,?,?)",str(id),str(customer),str(session),str(op),str(actor),delta,after,kind,reason,source,ts(clock.instant()));
        if(!"CONSUMPTION".equals(kind))audit.write("GAMING_TIME_"+kind,"GAMING_TIME",id,null,Map.of("customerId",customer,"deltaSeconds",delta,"balanceAfter",after),reason,AuditVisibility.MANAGEMENT);
    }
    public long balance(UUID id) {return jdbc.query("SELECT balance_seconds FROM gaming_time_accounts WHERE customer_id=?",(r,n)->r.getLong(1),str(id)).stream().findFirst().orElse(0L);}
    public Set<UUID> reservedStations(Collection<UUID> ids, Instant now) {
        return reservations.unavailableResources(ids,now,now.plus(1,java.time.temporal.ChronoUnit.MICROS),
                ReservationAvailabilityPolicy.RESOURCE_NON_BLOCKING,null);
    }

    public Map<String,Object> waiting(UUID station) {return jdbc.queryForList("SELECT * FROM gaming_station_assignments WHERE resource_id=? AND status='WAITING_FOR_LOGIN' AND expires_at>?",str(station),ts(clock.instant())).stream().findFirst().orElse(null);}
    public Map<String,Object> assignment(UUID id) {return jdbc.queryForList("SELECT * FROM gaming_station_assignments WHERE id=?",str(id)).stream().findFirst().orElseThrow(()->fail(HttpStatus.NOT_FOUND,"Assignment not found"));}
    @Transactional public void expireWaiting(Instant now) {jdbc.update("UPDATE gaming_station_assignments SET status='EXPIRED' WHERE status='WAITING_FOR_LOGIN' AND expires_at<=?",ts(now));}
    private boolean hasEntry(String source) {return jdbc.queryForObject("SELECT COUNT(*) FROM gaming_time_ledger WHERE source_key=?",Integer.class,source)>0;}
    private User lockCustomer(UUID id,boolean active) {return users.findByIdForUpdate(id).filter(u->u.getRole()==Role.CUSTOMER && (!active || u.isActive() && !u.isDeleted())).orElseThrow(()->fail(HttpStatus.UNPROCESSABLE_ENTITY,"Registered customer is unavailable"));}
    private void requireAccess(UUID id) {
        var actor=current.requireCurrentUser();
        if(actor.role()==Role.CUSTOMER ? !actor.id().equals(id) : !RolePermissions.has(actor.role(),Permission.CUSTOMER_READ) || actor.role()==Role.EMPLOYEE && scope.assignedResources(actor).isEmpty())throw fail(HttpStatus.FORBIDDEN,"Gaming time access denied");
    }
    private UUID financialContext(AuthenticatedUser actor) {
        if(actor.role()==Role.EMPLOYEE)return scope.assignedResources(actor).stream().filter(id->physicalResources.findById(id).map(r->r.getType()==ResourceType.GAMING_PC).orElse(false)).sorted().findFirst().orElseThrow(()->fail(HttpStatus.FORBIDDEN,"No assigned payment location"));
        return jdbc.query("SELECT id FROM physical_resources WHERE resource_type='GAMING_PC' ORDER BY id LIMIT 1",(r,n)->UUID.fromString(r.getString(1))).stream().findFirst().orElse(null);
    }
    private static void requireStaff(AuthenticatedUser actor,Permission permission) {if(actor.role()==Role.CUSTOMER || !RolePermissions.has(actor.role(),permission))throw fail(HttpStatus.FORBIDDEN,"Operation is not authorized");}
    private static ApplicationException fail(HttpStatus status,String message){return new ApplicationException(status,message);}
    private static boolean blank(String s){return s==null || s.isBlank();}
    private static String str(UUID id){return id==null?null:id.toString();}
    private static UUID uuid(Object value){return value==null?null:UUID.fromString(value.toString());}
    private static Timestamp ts(Instant value){return Timestamp.from(value);}
    private static Instant min(Instant a,Instant b){return a.isBefore(b)?a:b;}
}
