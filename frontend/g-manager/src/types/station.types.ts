export type StationOperationalStatus = 'AVAILABLE' | 'MAINTENANCE' | 'RETIRED'
export type StationEffectiveStatus = 'ADMIN_ASSIGNED'|'ADMINISTRATIVE_SESSION'|'LOCK_PENDING'|'WAITING_FOR_LOGIN'|StationOperationalStatus | 'PREPARATION_REQUIRED' | 'IN_SESSION' | 'OFFLINE'
export type ApplicationType = 'LAUNCHER' | 'GAME' | 'HELPER'

export interface ApplicationDefinition {
  id:string;code:string;name:string;type:ApplicationType;executablePath:string
  publisher?:string;publisherCertificateThumbprint?:string;executableSha256?:string;minimumFileVersion?:string;defaultArguments?:string;active:boolean;version:number
}
export interface ApplicationDefinitionInput extends Omit<ApplicationDefinition, 'id'|'version'> { version?:number }
export interface ApplicationProfileEntry {
  id:string;applicationDefinitionId:string;applicationName:string;applicationType:ApplicationType
  requiredProcess:boolean;autoStart:boolean;launchOrder:number;argumentsOverride?:string;dependencyGroup?:string;version:number
}
export interface ApplicationProfile {
  id:string;code:string;name:string;description?:string;active:boolean
  configurationVersion:number;version:number;entries:ApplicationProfileEntry[]
}
export interface ApplicationProfileInput {
  code:string;name:string;description?:string;active:boolean;version?:number
  entries:Array<{applicationDefinitionId:string;requiredProcess:boolean;autoStart:boolean;launchOrder:number;argumentsOverride?:string;dependencyGroup?:string}>
}
export interface StationOverview {
  stationProfileId?:string;resourceId:string;resourceCode:string;resourceName:string
  areaId:string;locationId:string;operationalStatus:StationOperationalStatus
  effectiveStatus:StationEffectiveStatus;applicationProfileId?:string;applicationProfileName?:string
  clientMode?:'DEVELOPMENT'|'PRODUCTION'
  configurationVersion:number;clientEnabled:boolean;heartbeatIntervalSeconds:number
  offlineGraceSeconds:number;lastHeartbeatAt?:string;clientVersion?:string;activeSessionId?:string;version?:number
  locationName?:string;areaName?:string
}
export interface StationProfileInput {
  operationalStatus:StationOperationalStatus;applicationProfileId?:string;clientEnabled:boolean
  heartbeatIntervalSeconds:number;offlineGraceSeconds:number;version?:number
}
export type MachineIdentityStatus = 'ACTIVE'|'ROTATING'|'REVOKED'
export interface MachineIdentity { id:string;stationId:string;keyVersion:number;status:MachineIdentityStatus
  publicKeyFingerprint:string;enrolledAt:string;overlapExpiresAt?:string;revokedAt?:string;lastAuthenticatedAt?:string }
export interface EnrollmentToken { tokenId:string;stationId:string;purpose:'INITIAL'|'ROTATION';enrollmentToken:string;expiresAt:string }
export interface GamingClientPackage { version:string;status:string;downloadUrl:string;sha256:string;signingSubject?:string;minimumVersion?:string }
export interface GamingClientPackageAvailability { available:boolean;message:string }
export interface StationClientManagementStatus {
  windows?: { version: string; edition?: string; architecture: string; build: number; revision?: number;
    provider?: string; verification: string; recovery: string; limitation?: string } | null
  clientVersion?:string;lastHeartbeatAt?:string;online:boolean
  installationStatus?:'INSTALLED'|'DEVELOPMENT';updateStatus?:string;maintenanceActive?:boolean;errorCode?:string
}
