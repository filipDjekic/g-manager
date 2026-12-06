package com.game_manager.gm.reservation;

import java.time.Instant;
import java.util.List;
import java.util.Collection;
import java.util.UUID;
import org.springframework.data.jpa.repository.JpaRepository;
import org.springframework.data.jpa.repository.JpaSpecificationExecutor;
import org.springframework.data.jpa.repository.Query;
import org.springframework.data.repository.query.Param;

public interface ReservationRepository
        extends JpaRepository<Reservation, UUID>, JpaSpecificationExecutor<Reservation>, ReservationSummaryRepository {
    @Query("""
            select distinct r.resourceId from Reservation r where r.resourceId in :ids
                and r.status not in :excluded and r.startTime < :end and r.endTime > :start
                and (:excludeId is null or r.id <> :excludeId)
            """)
    java.util.Set<UUID> unavailableResources(@Param("ids") Collection<UUID> ids,
            @Param("start") Instant start, @Param("end") Instant end,
            @Param("excluded") List<ReservationStatus> excluded, @Param("excludeId") UUID excludeId);
    @Query("""
            select new com.game_manager.gm.reservation.ResourceBusyInterval(r.resourceId, r.startTime, r.endTime)
            from Reservation r where r.resourceId in :ids and r.status not in :excluded
                and r.startTime < :to and r.endTime > :from
            """)
    List<ResourceBusyInterval> resourceIntervals(@Param("ids") Collection<UUID> ids,
            @Param("from") Instant from, @Param("to") Instant to,
            @Param("excluded") List<ReservationStatus> excluded);

    @Query(value="SELECT COUNT(*) FROM gaming_sessions WHERE reservation_id=:reservationId AND status='ACTIVE'",nativeQuery=true)
    long activeSessionCount(@Param("reservationId") String reservationId);

    @Query(value = """
            SELECT DISTINCT reservation_id FROM gaming_station_assignments
            WHERE reservation_id IN (:ids) AND status='WAITING_FOR_LOGIN' AND expires_at>:now
            """, nativeQuery = true)
    List<String> waitingReservationIds(@Param("ids") Collection<String> ids, @Param("now") Instant now);

    @org.springframework.data.jpa.repository.Modifying
    @Query(value = "UPDATE gaming_station_assignments SET status='CANCELLED' WHERE reservation_id=:id AND status='WAITING_FOR_LOGIN'", nativeQuery = true)
    int cancelWaitingAssignments(@Param("id") String id);

    @org.springframework.data.jpa.repository.Lock(jakarta.persistence.LockModeType.PESSIMISTIC_WRITE)
    @Query("select r from Reservation r where r.id = :id")
    java.util.Optional<Reservation> findByIdForUpdate(@Param("id") UUID id);
    @org.springframework.data.jpa.repository.Lock(jakarta.persistence.LockModeType.PESSIMISTIC_WRITE)
    @Query("""
            select r from Reservation r where r.employeeId=:employeeId
              and r.status not in :excludedStatuses and r.startTime<:endTime and r.endTime>:startTime
              and (:excludeId is null or r.id<>:excludeId)
              and not exists (select p.id from PhysicalResource p where p.id=r.resourceId
                and p.type in (com.game_manager.gm.resource.ResourceType.GAMING_PC,
                    com.game_manager.gm.resource.ResourceType.PLAYSTATION, com.game_manager.gm.resource.ResourceType.SIMULATOR))
            """)
    List<Reservation> findConflictingForUpdate(@Param("employeeId") UUID employeeId,
            @Param("startTime") Instant startTime, @Param("endTime") Instant endTime,
            @Param("excludedStatuses") List<ReservationStatus> excludedStatuses, @Param("excludeId") UUID excludeId);

    @org.springframework.data.jpa.repository.Lock(jakarta.persistence.LockModeType.PESSIMISTIC_WRITE)
    @Query("""
            select r from Reservation r where r.resourceId=:resourceId
              and r.status not in :excludedStatuses and r.startTime<:endTime and r.endTime>:startTime
              and (:excludeId is null or r.id<>:excludeId)
            """)
    List<Reservation> findResourceConflictingForUpdate(@Param("resourceId") UUID resourceId,
            @Param("startTime") Instant startTime, @Param("endTime") Instant endTime,
            @Param("excludedStatuses") List<ReservationStatus> excludedStatuses, @Param("excludeId") UUID excludeId);

    @Query("""
            select r from Reservation r
            where r.employeeId = :employeeId
              and r.status not in :excludedStatuses
              and r.startTime < :endTime
              and r.endTime > :startTime
              and (:excludeId is null or r.id <> :excludeId)
              and not exists (select p.id from PhysicalResource p where p.id=r.resourceId
                and p.type in (com.game_manager.gm.resource.ResourceType.GAMING_PC,
                    com.game_manager.gm.resource.ResourceType.PLAYSTATION, com.game_manager.gm.resource.ResourceType.SIMULATOR))
            """)
    List<Reservation> findConflicting(
            @Param("employeeId") UUID employeeId,
            @Param("startTime") Instant startTime,
            @Param("endTime") Instant endTime,
            @Param("excludedStatuses") List<ReservationStatus> excludedStatuses,
            @Param("excludeId") UUID excludeId);

    @Query("""
            select r from Reservation r where r.resourceId=:resourceId
              and r.status not in :excludedStatuses and r.startTime<:endTime and r.endTime>:startTime
              and (:excludeId is null or r.id<>:excludeId)
            """)
    List<Reservation> findResourceConflicting(@Param("resourceId") UUID resourceId,
            @Param("startTime") Instant startTime,@Param("endTime") Instant endTime,
            @Param("excludedStatuses") List<ReservationStatus> excludedStatuses,@Param("excludeId") UUID excludeId);

    @Query("""
            select new com.game_manager.gm.reservation.ReservationBusyInterval(r.employeeId, r.startTime, r.endTime)
            from Reservation r where r.resourceId = :resourceId and r.status not in :excludedStatuses
                and r.startTime < :to and r.endTime > :from order by r.startTime
            """)
    List<ReservationBusyInterval> findResourceBlockingBetween(@Param("resourceId") UUID resourceId,
            @Param("from") Instant from, @Param("to") Instant to,
            @Param("excludedStatuses") List<ReservationStatus> excludedStatuses);

    @Query("""
            select new com.game_manager.gm.reservation.ReservationBusyInterval(
                r.employeeId, r.startTime, r.endTime)
            from Reservation r
            where r.employeeId in :employeeIds
              and not exists (select p.id from PhysicalResource p where p.id=r.resourceId
                and p.type in (com.game_manager.gm.resource.ResourceType.GAMING_PC,
                    com.game_manager.gm.resource.ResourceType.PLAYSTATION, com.game_manager.gm.resource.ResourceType.SIMULATOR))
              and r.status not in :excludedStatuses
              and r.startTime < :to and r.endTime > :from
            order by r.employeeId, r.startTime
            """)
    List<ReservationBusyInterval> findBlockingBetween(
            @Param("employeeIds") Collection<UUID> employeeIds,
            @Param("from") Instant from,
            @Param("to") Instant to,
            @Param("excludedStatuses") List<ReservationStatus> excludedStatuses);

    @Query("""
            select r from Reservation r
            where r.startTime < :to and r.endTime > :from
              and (:employeeId is null or r.employeeId = :employeeId)
            order by r.startTime, r.id
            """)
    List<Reservation> findCalendarBetween(
            @Param("from") Instant from,
            @Param("to") Instant to,
            @Param("employeeId") UUID employeeId);

    @Query("""
            select new com.game_manager.gm.reservation.CustomerReservationSummary(
                r.customerId, count(r),
                sum(case when r.status = com.game_manager.gm.reservation.ReservationStatus.COMPLETED then 1 else 0 end),
                max(r.startTime))
            from Reservation r where r.customerId in :customerIds group by r.customerId
            """)
    List<CustomerReservationSummary> summarizeCustomers(@Param("customerIds") Collection<UUID> customerIds);

    @Query("select r from Reservation r where r.customerId=:customerId order by r.startTime desc,r.id desc")
    org.springframework.data.domain.Page<Reservation> customerHistory(@Param("customerId") UUID customerId,
            org.springframework.data.domain.Pageable pageable);

    @Query("""
            select new com.game_manager.gm.reservation.ReservationStatusTotal(r.status, count(r))
            from Reservation r
            where r.startTime >= :from and r.startTime < :to
            group by r.status
            """)
    List<ReservationStatusTotal> countByStatusBetween(
            @Param("from") Instant from, @Param("to") Instant to);

    @Query("""
            select count(r) from Reservation r
            where r.employeeId = :employeeId
              and r.status = :status
              and r.startTime >= :from and r.startTime < :to
            """)
    long countForEmployeeAndStatusBetween(
            @Param("employeeId") UUID employeeId,
            @Param("status") ReservationStatus status,
            @Param("from") Instant from,
            @Param("to") Instant to);

    @Query("""
            select new com.game_manager.gm.reservation.ReservationAnalyticsRow(
                r.id, r.employeeId, r.startTime, r.endTime, r.status)
            from Reservation r
            where r.startTime >= :from and r.startTime < :to
              and (:employeeId is null or r.employeeId = :employeeId)
              and not exists (select p.id from PhysicalResource p where p.id=r.resourceId
                and p.type in (com.game_manager.gm.resource.ResourceType.GAMING_PC,
                    com.game_manager.gm.resource.ResourceType.PLAYSTATION, com.game_manager.gm.resource.ResourceType.SIMULATOR))
            order by r.startTime, r.id
            """)
    List<ReservationAnalyticsRow> analyticsBetween(
            @Param("from") Instant from, @Param("to") Instant to,
            @Param("employeeId") UUID employeeId);
}
