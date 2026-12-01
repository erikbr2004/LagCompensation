///////////////////////////////////////////////////////////////////////////////
//
// LagCompensation - server only lag compensation for SWAT 4 multiplayer.
//
// Spawned on the server through [Engine.GameEngine] ServerActors and never
// replicated, so clients do not need this package.
//
// How it works:
//  * Every SampleInterval seconds the position, body yaw, crouch/lean state
//    and crouch animation progress of every tracked pawn are stored in a ring
//    buffer (64 samples per pawn).
//  * When a remote player fires, the weapon asks this hook to resolve the shot
//    (see SwatEquipment.LagCompensationHook). The shot is evaluated at the
//    moment the shooter saw it: now - (round trip time + one server frame).
//  * Targets are never moved. For every target that moved, turned or crouched
//    since then, the bullet ray is carried from the target's past frame into
//    its current frame and traced against the target's current body. The
//    transform is the translation and yaw rotation the body went through and,
//    for players who crouched or stood up, a vertical scale that keeps the
//    feet on the feet and the eyes on the eyes. That is equivalent to tracing
//    the original ray against the target's past position, orientation and
//    height. The world is still traced with the original ray, so walls keep
//    blocking and penetration still works.
//  * All hits are sorted by distance along the original ray and handed to the
//    stock FiredWeapon.HandleBallisticImpact(), so damage, armor, penetration
//    and effects behave exactly like the unmodified game.
//
// Crouching: when a pawn crouches, its origin (the collision center) drops
// 16uu at once (CollisionHeight 68 -> CrouchHeight 52), which the translation
// already covers. The crouch animation then lowers the eyes of the third
// person player model from 30uu to 6uu above the origin ([SwatGame.SwatPlayer]
// PawnModelApparentBaseEyeHeight and PawnModelApparentCrouchEyeHeight in
// SwatPawn.ini), so the eyes go from 98uu to 58uu above the feet. The
// animation is modelled as a linear blend over CrouchTransitionTime seconds.
//
// Limitations: lean and the upper body aim are not rewound, and the crouch
// correction is vertical only (the legs fold, and the crouched head may be a
// little ahead of the standing one). Lean changes are counted and logged
// (bLogShots).
//
// Announcement: while players are on the server, the manager names the mod
// and its author in their chat, kAnnouncementFirstDelay seconds after the map
// loads and then every AnnouncementInterval seconds (bShowAnnouncement). It
// uses the 'Caption' message type, which the stock client prints in the chat
// as it is, color tags included, so clients still need nothing.
//

// Configuration lives in the server's main ini (Swat4DedicatedServer.ini or
// Swat4.ini), section [LagCompensation.LagCompensationManager]. Those files are
// excluded from SWAT's config MD5 check; any other new .ini file would make
// unmodified clients fail to connect ("unexpected number of configuration
// files").
class LagCompensationManager extends SwatEquipment.LagCompensationHook
    config;

const kVersion       = "1.0.4";
const kHistorySize   = 64;
const kMinOffset     = 1.0;     // displacements smaller than this are ignored (unreal units)
const kMinYawDelta   = 182;     // turns smaller than this are ignored (182 = 1 degree)

// Eyes of the third person player model above the pawn's origin, standing and
// crouched ([SwatGame.SwatPlayer] in SwatPawn.ini). They describe the stock
// model and animations, which a server cannot change, so they are constants.
const kStandingEyeHeight = 30.0;
const kCrouchedEyeHeight = 6.0;

// Announcement in the players' chat.
const kAnnouncementFirstDelay  = 60.0;  // seconds after the map loads
const kMinAnnouncementInterval = 30.0;  // shorter intervals are raised to this

// Pose bits stored in PawnHistory.SamplePose.
const kPoseCrouched  = 1;
const kPoseLeanLeft  = 2;
const kPoseLeanRight = 4;

struct PawnHistory
{
    var Pawn   Target;
    var bool   bPlayerModel;        // a player: its crouch height can be corrected
    var float  SampleTime[64];
    var vector SampleLocation[64];
    var int    SampleYaw[64];       // body yaw, 0..65535
    var byte   SamplePose[64];      // kPose* bits
    var float  SampleCrouch[64];    // crouch animation progress, 0 standing .. 1 crouched
    var int    Newest;              // index of the newest sample
    var int    Count;               // number of valid samples
};

// A target that is compensated for the current shot.
struct RewoundTarget
{
    var Pawn    Target;
    var vector  PastLocation;
    var rotator PastRotation;       // yaw only
    var vector  CurrentLocation;
    var rotator CurrentRotation;    // yaw only
    var int     YawDelta;           // current - past, -32768..32767
    var byte    PastPose;
    var byte    CurrentPose;
    var bool    bPoseChanged;       // crouch/lean changed between the shot time and now
    var float   CrouchAge;          // seconds since the crouch state changed, -1 if not within the rewind window

    // Crouch correction: feet and eyes of the model relative to the pawn's
    // origin, at the shot time and now.
    var bool    bCrouchCorrected;
    var float   PastFootZ;
    var float   PastEyeZ;
    var float   CurrentFootZ;
    var float   CurrentEyeZ;
    var float   VerticalScale;      // (current eyes - feet) / (past eyes - feet)

    // For the log (bLogShots).
    var byte    LegacyResult;       // the 1.0.2 transform: 0 = not traced, 1 = miss, 2 = hit
    var ESkeletalRegion LegacyRegion;
    var float   LegacyDistance;
    var byte    Reached;            // 1 when the bullet reached this target
    var ESkeletalRegion ReachedRegion;
};

struct BallisticHit
{
    var Actor           Victim;
    var vector          HitLocation;
    var vector          HitNormal;
    var Material        HitMaterial;
    var ESkeletalRegion HitRegion;
    var vector          ExitLocation;
    var vector          ExitNormal;
    var Material        ExitMaterial;
    var vector          Direction;      // bullet direction in the frame of the hit
    var float           Distance;       // along the original ray
    var int             RewoundIndex;   // index into the shot's RewoundTarget list, -1 if none
};

// Server configuration ([LagCompensation.LagCompensationManager] in the main ini).
var config bool  bEnabled;
var config float MaxRewindTime;          // seconds; upper bound for any rewind
var config float PingScale;              // fraction of the round trip time to rewind
var config float ExtraRewindTime;        // seconds added to every rewind
var config bool  bAddServerFrameTime;    // add the average server frame time to the rewind
var config bool  bUseServerMeasuredPing; // prefer the server's own ping measurement
var config float SampleInterval;         // seconds between position samples
var config float TeleportDistance;       // a jump larger than this resets a pawn's history
var config bool  bCompensateAI;          // also compensate AI pawns (COOP)
var config bool  bCompensateRotation;    // also rewind the target's body yaw
var config bool  bCompensateCrouch;      // also correct the height of players who crouched or stood up
var config float CrouchTransitionTime;   // seconds the crouch/stand animation takes
var config bool  bLogShots;              // log compensated impacts (for tuning)
var config bool  bLogPoseChangesOnly;    // with bLogShots, only log impacts whose target changed pose
var config bool  bShowAnnouncement;      // name the mod and its author in the players' chat
var config float AnnouncementInterval;   // seconds between announcements (at least 30)

struct PingInfo
{
    var PlayerController Controller;
    var float            RoundTrip;    // real seconds
    var float            NextUpdate;   // game time
};

var private array<PawnHistory> Histories;
var private array<PingInfo> PingCache;
var private float LastSampleTime;
var private float AverageFrameTime;
var private float NextAnnouncementTime;

// Statistics for the current map (the manager is spawned again on every map).
var private int CompensatedImpacts;         // impacts on compensated targets
var private int PoseChangedImpacts;         // ... whose crouch/lean changed within the rewind window
var private int CrouchCorrectedImpacts;     // ... whose height was corrected
var private int CrouchRecoveredImpacts;     // ... that the 1.0.2 transform would have missed (bLogShots)
var private int CrouchRegionChangedImpacts; // ... that it would have hit on another body region (bLogShots)
var private int CrouchLostImpacts;          // misses that the 1.0.2 transform would have hit (bLogShots)

///////////////////////////////////////////////////////////////////////////////

event PostBeginPlay()
{
    Super.PostBeginPlay();

    log("LagCompensation "$kVersion$": enabled="$bEnabled$" rotation="$bCompensateRotation
        $" crouch="$bCompensateCrouch$" CrouchTransitionTime="$CrouchTransitionTime
        $" MaxRewindTime="$MaxRewindTime$" PingScale="$PingScale$" ExtraRewindTime="$ExtraRewindTime
        $" history="$(kHistorySize * SampleInterval)$"s announcement="$bShowAnnouncement
        $" AnnouncementInterval="$GetAnnouncementInterval()$"s");

    NextAnnouncementTime = Level.TimeSeconds + kAnnouncementFirstDelay;
}

event Tick(float DeltaTime)
{
    local Pawn P;

    if (!bEnabled)
        return;

    if (bShowAnnouncement && Level.TimeSeconds >= NextAnnouncementTime)
        Announce();

    AverageFrameTime = AverageFrameTime * 0.9 + DeltaTime * 0.1;

    if (Level.TimeSeconds - LastSampleTime < SampleInterval)
        return;
    LastSampleTime = Level.TimeSeconds;

    PruneHistories();

    foreach DynamicActors(class'Pawn', P)
    {
        if (ShouldTrack(P))
            RecordSample(P);
    }
}

///////////////////////////////////////////////////////////////////////////////
// History

private function bool ShouldTrack(Pawn P)
{
    if (P == None || P.bDeleteMe || !P.bCollideActors || P.IsDead())
        return false;

    return P.IsA('NetPlayer') || bCompensateAI;
}

private function PruneHistories()
{
    local int i;

    for (i = Histories.Length - 1; i >= 0; --i)
    {
        if (Histories[i].Target == None || Histories[i].Target.bDeleteMe)
            Histories.Remove(i, 1);
    }

    for (i = PingCache.Length - 1; i >= 0; --i)
    {
        if (PingCache[i].Controller == None || PingCache[i].Controller.bDeleteMe)
            PingCache.Remove(i, 1);
    }
}

private function int FindHistory(Pawn P)
{
    local int i;

    for (i = 0; i < Histories.Length; ++i)
    {
        if (Histories[i].Target == P)
            return i;
    }

    return -1;
}

private function RecordSample(Pawn P)
{
    local int i, Prev, Next;
    local float Crouch;

    i = FindHistory(P);
    if (i < 0)
    {
        i = Histories.Length;
        Histories.Length = i + 1;
        Histories[i].Target = P;
        Histories[i].bPlayerModel = P.IsA('SwatPlayer');
        Histories[i].Newest = 0;
        Histories[i].Count = 0;
    }

    Prev = Histories[i].Newest;

    // Respawns and teleports must not be interpolated across.
    if (Histories[i].Count > 0
        && VSize(P.Location - Histories[i].SampleLocation[Prev]) > TeleportDistance)
        Histories[i].Count = 0;

    if (Histories[i].Count > 0)
        Crouch = AdvanceCrouch(Histories[i].SampleCrouch[Prev], P.bIsCrouched,
                               Level.TimeSeconds - Histories[i].SampleTime[Prev]);
    else if (P.bIsCrouched)
        Crouch = 1.0;
    else
        Crouch = 0.0;

    Next = (Prev + 1) % kHistorySize;
    Histories[i].SampleTime[Next] = Level.TimeSeconds;
    Histories[i].SampleLocation[Next] = P.Location;
    Histories[i].SampleYaw[Next] = P.Rotation.Yaw & 65535;
    Histories[i].SamplePose[Next] = GetPose(P);
    Histories[i].SampleCrouch[Next] = Crouch;
    Histories[i].Newest = Next;
    Histories[i].Count = Min(Histories[i].Count + 1, kHistorySize);
}

// Crouch animation progress (0 standing .. 1 crouched) after moving for
// DeltaTime seconds towards the pawn's crouch state.
private function float AdvanceCrouch(float Progress, bool bCrouched, float DeltaTime)
{
    if (CrouchTransitionTime <= 0)
    {
        if (bCrouched)
            return 1.0;
        return 0.0;
    }

    if (bCrouched)
        return FMin(Progress + DeltaTime / CrouchTransitionTime, 1.0);

    return FMax(Progress - DeltaTime / CrouchTransitionTime, 0.0);
}

// Fills R with the state of history entry i at game time T and now: position
// (interpolated), body yaw (interpolated along the shortest arc), crouch
// animation progress (interpolated) and crouch/lean pose (the last one
// recorded at or before T). Also notes whether the pose changed between T and
// now, and how long ago the crouch state last changed within that window.
private function bool GetPastState(int i, float T, out RewoundTarget R)
{
    local int Newer, Older, Step;
    local float Alpha, PastCrouch, CurrentCrouch;
    local Pawn Target;
    local bool bCrouchedNow, bFound;

    Target = Histories[i].Target;

    R.Target = Target;
    R.CurrentLocation = Target.Location;
    R.CurrentRotation = YawRotator(Target.Rotation.Yaw & 65535);
    R.CurrentPose = GetPose(Target);
    R.bPoseChanged = false;
    R.CrouchAge = -1;
    R.bCrouchCorrected = false;
    R.VerticalScale = 1.0;
    R.LegacyResult = 0;
    R.Reached = 0;

    if (Histories[i].Count == 0)
        return false;

    bCrouchedNow = Target.bIsCrouched;
    Newer = Histories[i].Newest;
    CurrentCrouch = AdvanceCrouch(Histories[i].SampleCrouch[Newer], bCrouchedNow,
                                  Level.TimeSeconds - Histories[i].SampleTime[Newer]);

    if (T >= Histories[i].SampleTime[Newer])
    {
        R.PastLocation = R.CurrentLocation;
        R.PastRotation = R.CurrentRotation;
        R.PastPose = R.CurrentPose;
        PastCrouch = CurrentCrouch;
    }
    else
    {
        if (Histories[i].SamplePose[Newer] != R.CurrentPose)
            R.bPoseChanged = true;
        if (IsCrouchedPose(Histories[i].SamplePose[Newer]) != bCrouchedNow)
            R.CrouchAge = 0;    // changed after the newest sample

        for (Step = 1; Step < Histories[i].Count; ++Step)
        {
            Older = (Newer - 1 + kHistorySize) % kHistorySize;

            if (Histories[i].SamplePose[Older] != R.CurrentPose)
                R.bPoseChanged = true;
            if (R.CrouchAge < 0 && IsCrouchedPose(Histories[i].SamplePose[Older]) != bCrouchedNow)
                R.CrouchAge = Level.TimeSeconds - Histories[i].SampleTime[Newer];

            if (Histories[i].SampleTime[Older] <= T)
            {
                Alpha = (T - Histories[i].SampleTime[Older])
                      / FMax(Histories[i].SampleTime[Newer] - Histories[i].SampleTime[Older], 0.0001);
                R.PastLocation = Histories[i].SampleLocation[Older]
                               + (Histories[i].SampleLocation[Newer] - Histories[i].SampleLocation[Older]) * Alpha;
                R.PastRotation = YawRotator(Histories[i].SampleYaw[Older]
                    + int(float(NormalizeYawDelta(Histories[i].SampleYaw[Newer] - Histories[i].SampleYaw[Older])) * Alpha));
                R.PastPose = Histories[i].SamplePose[Older];
                PastCrouch = Lerp(Alpha, Histories[i].SampleCrouch[Older], Histories[i].SampleCrouch[Newer]);
                bFound = true;
                break;
            }

            Newer = Older;
        }

        if (!bFound)
        {
            // Older than the whole history: use the oldest sample.
            R.PastLocation = Histories[i].SampleLocation[Newer];
            R.PastRotation = YawRotator(Histories[i].SampleYaw[Newer]);
            R.PastPose = Histories[i].SamplePose[Newer];
            PastCrouch = Histories[i].SampleCrouch[Newer];
        }
    }

    R.YawDelta = NormalizeYawDelta(R.CurrentRotation.Yaw - R.PastRotation.Yaw);

    // Feet and eyes of the model relative to the pawn's origin. The origin
    // itself drops (CollisionHeight - CrouchHeight) as soon as the pawn
    // crouches; the animation then moves the feet and the eyes relative to it.
    R.PastFootZ = -Lerp(PastCrouch, Target.Default.CollisionHeight, Target.CrouchHeight);
    R.CurrentFootZ = -Lerp(CurrentCrouch, Target.Default.CollisionHeight, Target.CrouchHeight);
    R.PastEyeZ = Lerp(PastCrouch, kStandingEyeHeight, kCrouchedEyeHeight);
    R.CurrentEyeZ = Lerp(CurrentCrouch, kStandingEyeHeight, kCrouchedEyeHeight);

    if (bCompensateCrouch && Histories[i].bPlayerModel
        && Abs((R.CurrentEyeZ - R.CurrentFootZ) - (R.PastEyeZ - R.PastFootZ)) >= kMinOffset)
    {
        R.bCrouchCorrected = true;
        R.VerticalScale = (R.CurrentEyeZ - R.CurrentFootZ) / (R.PastEyeZ - R.PastFootZ);
    }

    return true;
}

private function byte GetPose(Pawn P)
{
    local byte Pose;

    if (P.bIsCrouched)
        Pose = kPoseCrouched;

    if (P.LeanState == kLeanStateLeft)
        Pose += kPoseLeanLeft;
    else if (P.LeanState == kLeanStateRight)
        Pose += kPoseLeanRight;

    return Pose;
}

private function bool IsCrouchedPose(byte Pose)
{
    return (Pose & kPoseCrouched) != 0;
}

private function string PoseToString(byte Pose)
{
    local string S;

    if ((Pose & kPoseCrouched) != 0)
        S = "crouched";
    else
        S = "standing";

    if ((Pose & kPoseLeanLeft) != 0)
        S = S$"+lean left";
    else if ((Pose & kPoseLeanRight) != 0)
        S = S$"+lean right";

    return S;
}

private function string RegionToString(ESkeletalRegion Region)
{
    switch (Region)
    {
        case REGION_Head:     return "head";
        case REGION_Torso:    return "torso";
        case REGION_LeftArm:  return "left arm";
        case REGION_RightArm: return "right arm";
        case REGION_LeftLeg:  return "left leg";
        case REGION_RightLeg: return "right leg";
    }

    return "none";
}

// Wraps a yaw difference to -32768..32767 (the shortest way around).
private function int NormalizeYawDelta(int Delta)
{
    Delta = Delta & 65535;
    if (Delta > 32767)
        Delta -= 65536;

    return Delta;
}

private function rotator YawRotator(int Yaw)
{
    local rotator R;

    R.Yaw = Yaw;
    return R;
}

// Carries a world point from the target's past frame into its current frame:
// the translation and yaw rotation the target's body went through since the
// shot time and, when bCrouch is set and the target crouched or stood up, the
// change of its height (the feet stay on the feet and the eyes on the eyes).
// Without the crouch part this is the 1.0.2 transform.
private function vector PastToCurrent(vector Point, RewoundTarget R, bool bCrouch)
{
    local vector Offset;

    Offset = Point - R.PastLocation;
    if (bCompensateRotation)
        Offset = (Offset << R.PastRotation) >> R.CurrentRotation;
    if (bCrouch && R.bCrouchCorrected)
        Offset.Z = R.CurrentFootZ + (Offset.Z - R.PastFootZ) * R.VerticalScale;

    return R.CurrentLocation + Offset;
}

///////////////////////////////////////////////////////////////////////////////
// Latency

// Round trip time in real seconds, refreshed at most once per second.
private function float GetRoundTripTime(PlayerController PC)
{
    local int i, PingMs;

    for (i = 0; i < PingCache.Length; ++i)
    {
        if (PingCache[i].Controller == PC)
            break;
    }

    if (i == PingCache.Length)
    {
        PingCache.Length = i + 1;
        PingCache[i].Controller = PC;
        PingCache[i].NextUpdate = 0;
    }

    if (Level.TimeSeconds >= PingCache[i].NextUpdate)
    {
        if (bUseServerMeasuredPing)
            PingMs = int(PC.ConsoleCommand("GETPING"));

        if (PingMs <= 0 && PC.PlayerReplicationInfo != None)
            PingMs = PC.PlayerReplicationInfo.Ping;

        PingCache[i].RoundTrip = FMax(PingMs, 0) / 1000.0;
        PingCache[i].NextUpdate = Level.TimeSeconds + 1.0;
    }

    return PingCache[i].RoundTrip;
}

// How far back in game time the shooter's view is.
private function float GetRewindTime(PlayerController PC)
{
    local float Rewind;

    Rewind = (GetRoundTripTime(PC) * PingScale + ExtraRewindTime) * Level.TimeDilation;

    if (bAddServerFrameTime)
        Rewind += AverageFrameTime;

    return FClamp(Rewind, 0.0, MaxRewindTime * Level.TimeDilation);
}

///////////////////////////////////////////////////////////////////////////////
// Announcement

private function float GetAnnouncementInterval()
{
    return FMax(AnnouncementInterval, kMinAnnouncementInterval);
}

// Sends the announcement to every human player on the server. Nothing is sent
// while the server is empty; either way the next try is one interval later.
private function Announce()
{
    local Controller C;
    local PlayerController PC;
    local string Text;
    local int Sent;

    NextAnnouncementTime = Level.TimeSeconds + GetAnnouncementInterval();

    Text = GetAnnouncementText();

    for (C = Level.ControllerList; C != None; C = C.NextController)
    {
        PC = PlayerController(C);
        if (PC == None || PC.bDeleteMe || PC.Player == None)
            continue;   // AI, or a controller without a connection

        // SwatChatPanel prints 'Caption' messages unchanged.
        PC.ClientMessage(Text, 'Caption');
        ++Sent;
    }

    if (bLogShots && Sent > 0)
        log("LagCompensation: announcement sent to "$Sent$" player(s)");
}

// LagCompensation v1.0.4 by <<|IF|>>ImLosT: your shots are checked against
// what you saw on your screen.
// With the chat's color ([c=RRGGBB]) and bold ([b] .. [\b]) tags. The angle
// quotes of the author's name are Chr(171) and Chr(187), so this file stays
// ASCII.
private function string GetAnnouncementText()
{
    return "[c=00C8C8][b]LagCompensation v"$kVersion$"[\\b] by "
        $"[c=00ff00]"$Chr(171)$"[c=ffffff]|[c=cd3700]IF[c=ffffff]|[c=00ff00]"$Chr(187)
        $"[c=cd3700]Im[c=00ff00]LosT"
        $"[c=FFFFFF]: your shots are checked against what you saw on your screen.";
}

///////////////////////////////////////////////////////////////////////////////
// Shot resolution

function bool CompensateBallisticFire(FiredWeapon Weapon, vector StartTrace, vector EndTrace)
{
    local Pawn Shooter, Target;
    local PlayerController PC;
    local float RewindTime, ShotTime, Momentum, RayLength, StopDistance;
    local RewoundTarget R;
    local array<RewoundTarget> Rewound;
    local array<BallisticHit> Hits;
    local BallisticHit Hit;
    local Actor Victim;
    local int i, t;

    if (!bEnabled || Weapon == None || Weapon.Ammo == None)
        return false;

    Shooter = Pawn(Weapon.Owner);
    if (Shooter == None)
        return false;

    // Only remote human players have latency to compensate.
    PC = PlayerController(Shooter.Controller);
    if (PC == None || PC == Level.GetLocalPlayerController())
        return false;

    RewindTime = GetRewindTime(PC);
    if (RewindTime <= 0)
        return false;
    ShotTime = Level.TimeSeconds - RewindTime;

    // Targets that were somewhere else, faced another way, stood at another
    // height or had another pose on the shooter's screen.
    for (i = 0; i < Histories.Length; ++i)
    {
        Target = Histories[i].Target;
        if (Target == None || Target == Shooter || Target.bDeleteMe
            || !Target.bCollideActors || Target.IsDead())
            continue;

        if (!GetPastState(i, ShotTime, R))
            continue;

        if (VSize(R.CurrentLocation - R.PastLocation) < kMinOffset
            && (!bCompensateRotation || Abs(R.YawDelta) < kMinYawDelta)
            && !R.bCrouchCorrected
            && !R.bPoseChanged)
            continue;

        Rewound[Rewound.Length] = R;
    }

    if (Rewound.Length == 0)
        return false;   // nobody moved, turned or changed pose: the stock code gives the same result

    RayLength = VSize(EndTrace - StartTrace);

    // 1. The original ray, minus the compensated pawns (they were not there).
    foreach Weapon.TraceActors(
        class'Actor', Victim,
        Hit.HitLocation, Hit.HitNormal, Hit.HitMaterial,
        EndTrace, StartTrace,
        /*optional extent*/,
        true,   //bSkeletalBoxTest
        Hit.HitRegion,
        true,   //bGetMaterial
        true,   //bFindExitLocation
        Hit.ExitLocation, Hit.ExitNormal, Hit.ExitMaterial)
    {
        if (IndexOfRewound(Rewound, Victim) >= 0)
            continue;

        Hit.Victim = Victim;
        Hit.Direction = Normal(Hit.HitLocation - StartTrace);
        Hit.Distance = VSize(Hit.HitLocation - StartTrace);
        Hit.RewoundIndex = -1;
        AddHit(Hits, Hit);
    }

    // 2. Each compensated pawn, hit by the ray carried into its current frame.
    for (t = 0; t < Rewound.Length; ++t)
    {
        if (TraceTarget(Weapon, Rewound[t].Target,
                        PastToCurrent(StartTrace, Rewound[t], true),
                        PastToCurrent(EndTrace, Rewound[t], true),
                        RayLength, Hit))
        {
            Hit.RewoundIndex = t;
            AddHit(Hits, Hit);
        }

        // For the log: what the 1.0.2 transform (no crouch correction) would have hit.
        if (bLogShots && Rewound[t].bCrouchCorrected)
        {
            if (TraceTarget(Weapon, Rewound[t].Target,
                            PastToCurrent(StartTrace, Rewound[t], false),
                            PastToCurrent(EndTrace, Rewound[t], false),
                            RayLength, Hit))
            {
                Rewound[t].LegacyResult = 2;
                Rewound[t].LegacyRegion = Hit.HitRegion;
                Rewound[t].LegacyDistance = Hit.Distance;
            }
            else
                Rewound[t].LegacyResult = 1;
        }
    }

    // 3. Resolve the impacts in order, exactly like FiredWeapon.BallisticFire().
    Momentum = Weapon.MuzzleVelocity * Weapon.Ammo.Mass;
    StopDistance = -1;  // the bullet was not stopped

    for (i = 0; i < Hits.Length; ++i)
    {
        t = Hits[i].RewoundIndex;
        if (t >= 0)
        {
            Rewound[t].Reached = 1;
            Rewound[t].ReachedRegion = Hits[i].HitRegion;
            NoteCompensatedImpact(Shooter, Rewound[t], RewindTime);
        }

        if (!Weapon.HandleBallisticImpact(
                Hits[i].Victim,
                Hits[i].HitLocation,
                Hits[i].HitNormal,
                Hits[i].Direction,
                Hits[i].HitMaterial,
                Hits[i].HitRegion,
                Momentum,
                Hits[i].ExitLocation,
                Hits[i].ExitNormal,
                Hits[i].ExitMaterial))
        {
            StopDistance = Hits[i].Distance;
            break;
        }
    }

    // 4. For the log: targets the crouch correction missed although the 1.0.2
    //    transform would have hit them (and the bullet would have got there).
    if (bLogShots)
    {
        for (t = 0; t < Rewound.Length; ++t)
        {
            if (Rewound[t].LegacyResult == 2 && Rewound[t].Reached == 0
                && (StopDistance < 0 || Rewound[t].LegacyDistance <= StopDistance))
                NoteCrouchMiss(Shooter, Rewound[t], RewindTime);
        }
    }

    return true;
}

// Traces RayStart-RayEnd (the original ray carried into the target's current
// frame) against Target alone. The transform keeps the fraction along the
// segment, so Distance is measured along the original ray (RayLength long).
private function bool TraceTarget(FiredWeapon Weapon, Pawn Target, vector RayStart, vector RayEnd,
                                  float RayLength, out BallisticHit Result)
{
    local BallisticHit Hit;
    local Actor Victim;
    local float SegmentLength;
    local bool bHit;

    SegmentLength = VSize(RayEnd - RayStart);
    if (SegmentLength <= 0)
        return false;

    foreach Weapon.TraceActors(
        class'Actor', Victim,
        Hit.HitLocation, Hit.HitNormal, Hit.HitMaterial,
        RayEnd, RayStart,
        /*optional extent*/,
        true,   //bSkeletalBoxTest
        Hit.HitRegion,
        true,   //bGetMaterial
        true,   //bFindExitLocation
        Hit.ExitLocation, Hit.ExitNormal, Hit.ExitMaterial)
    {
        if (Victim != Target)
            continue;

        Hit.Victim = Victim;
        Hit.Direction = Normal(Hit.HitLocation - RayStart);
        Hit.Distance = VSize(Hit.HitLocation - RayStart) / SegmentLength * RayLength;
        bHit = true;
        break;
    }

    if (bHit)
        Result = Hit;

    return bHit;
}

///////////////////////////////////////////////////////////////////////////////
// Statistics and logging

// Called when a bullet actually reaches a compensated target (after walls and
// anything else in front of it have been resolved).
private function NoteCompensatedImpact(Pawn Shooter, RewoundTarget R, float RewindTime)
{
    local string Kind;

    ++CompensatedImpacts;
    if (R.bPoseChanged)
        ++PoseChangedImpacts;
    if (R.bCrouchCorrected)
    {
        ++CrouchCorrectedImpacts;
        if (R.LegacyResult == 1)
            ++CrouchRecoveredImpacts;
        else if (R.LegacyResult == 2 && R.LegacyRegion != R.ReachedRegion)
            ++CrouchRegionChangedImpacts;
    }

    if (!bLogShots)
        return;

    if (R.bPoseChanged || R.bCrouchCorrected || !bLogPoseChangesOnly)
    {
        if (R.bPoseChanged)
            Kind = "POSE CHANGED";
        else
            Kind = "hit";

        log("LagCompensation: "$Kind$" "$DescribeShot(Shooter, R, RewindTime)
            $", region "$RegionToString(R.ReachedRegion)$CrouchDetails(R)
            $" [pose changed "$PoseChangedImpacts$"/"$CompensatedImpacts$"]");
    }

    if (CompensatedImpacts % 100 == 0)
        LogSummary();
}

// Called when the crouch correction made a bullet miss a target that the 1.0.2
// transform would have hit (bLogShots only).
private function NoteCrouchMiss(Pawn Shooter, RewoundTarget R, float RewindTime)
{
    ++CrouchLostImpacts;

    log("LagCompensation: CROUCH MISS "$DescribeShot(Shooter, R, RewindTime)$CrouchDetails(R));
}

private function LogSummary()
{
    log("LagCompensation: summary - "$CompensatedImpacts$" compensated impacts on this map, "
        $PoseChangedImpacts$" on targets whose crouch/lean changed within the rewind window ("
        $(float(PoseChangedImpacts) * 100.0 / float(CompensatedImpacts))$"%); crouch correction: "
        $CrouchCorrectedImpacts$" impacts, "$CrouchRecoveredImpacts$" that 1.0.2 would have missed, "
        $CrouchRegionChangedImpacts$" on another body region than 1.0.2, "
        $CrouchLostImpacts$" misses that 1.0.2 would have hit");
}

private function string DescribeShot(Pawn Shooter, RewoundTarget R, float RewindTime)
{
    return Shooter.GetHumanReadableName()$" -> "$R.Target.GetHumanReadableName()
        $" rewound "$int(RewindTime * 1000)$"ms, moved "$int(VSize(R.CurrentLocation - R.PastLocation))
        $"uu, turned "$int(Abs(R.YawDelta) * 360.0 / 65536.0)$"deg, pose "$PoseToString(R.PastPose)
        $" -> "$PoseToString(R.CurrentPose);
}

// ", eyes 98 -> 58uu, changed 180ms ago, 1.0.2: miss" for crouch corrected
// targets, "" otherwise. Eye heights are measured from the feet.
private function string CrouchDetails(RewoundTarget R)
{
    local string S;

    if (!R.bCrouchCorrected)
        return "";

    S = ", eyes "$int(R.PastEyeZ - R.PastFootZ + 0.5)$" -> "$int(R.CurrentEyeZ - R.CurrentFootZ + 0.5)$"uu";

    if (R.CrouchAge >= 0)
        S = S$", changed "$int(R.CrouchAge * 1000)$"ms ago";

    if (R.LegacyResult == 1)
        S = S$", 1.0.2: miss";
    else if (R.LegacyResult == 2)
        S = S$", 1.0.2: "$RegionToString(R.LegacyRegion);

    return S;
}

private function int IndexOfRewound(array<RewoundTarget> List, Actor A)
{
    local int i;

    for (i = 0; i < List.Length; ++i)
    {
        if (List[i].Target == A)
            return i;
    }

    return -1;
}

// Inserts keeping the list sorted by Distance.
private function AddHit(out array<BallisticHit> Hits, BallisticHit NewHit)
{
    local int i;

    i = Hits.Length;
    while (i > 0 && Hits[i - 1].Distance > NewHit.Distance)
        --i;

    Hits.Insert(i, 1);
    Hits[i] = NewHit;
}

///////////////////////////////////////////////////////////////////////////////

defaultproperties
{
    bEnabled=true
    MaxRewindTime=0.5
    PingScale=1.0
    ExtraRewindTime=0.0
    bAddServerFrameTime=true
    bUseServerMeasuredPing=true
    SampleInterval=0.01
    TeleportDistance=512
    bCompensateAI=true
    bCompensateRotation=true
    bCompensateCrouch=true
    CrouchTransitionTime=0.25
    bLogShots=false
    bLogPoseChangesOnly=false
    bShowAnnouncement=true
    AnnouncementInterval=300
}
