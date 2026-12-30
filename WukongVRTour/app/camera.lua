-- v4.3. UEVR Nightly-01143. All file names are relative to the profile data directory.
-- Only the engine tick consumes counts. Stereo writes the base, never the composed gaze.
local cfg = { enabled=true, eye_height=68, fly_enabled=true, fly_speed=350,
    mouse_sync_enabled=true, mouse_pitch_enabled=false, mouse_sens_x=0.12, mouse_sens_y=0.10,
    player_input=false, relative_mouse=false, vr_dlss65=false, quest_75_72=false, quest_screen_pct=75, quest_max_fps=72, panel_open=false, snap_turn_deg=30, sim_hmd_yaw_deg=0, sim_hmd_pitch_deg=0 }
local atan2 = math.atan2 or math.atan
local function clamp(x,a,b) return math.max(a,math.min(b,x)) end
local function norm(x) return (x+180)%360-180 end
local function finite(x) return type(x)=="number" and math.abs(x)<math.huge end
local paused, active, moving, ready, tracked = false,false,false,false,false
local reason, errors, ticks, callbacks, applied = "waiting",0,0,0,0
local last_error_tick, last_error_reason, healthy_ticks = 0,"",0
local health={callbacks=0,applied=0,observed=0}
local staged,observed=true,0
local function recordError(why)
    errors=errors+1
    last_error_tick,last_error_reason,healthy_ticks=ticks,why,0
    health.since=nil
end
local base_yaw, mouse_yaw, mouse_pitch = nil,0,0
local hmd_yaw, hmd_pitch, hmd_roll, final_yaw, final_pitch = 0,0,0,0,0
local last_view, next_report, last_config, identity = nil,0,nil,nil
local px,py,pz,cx,cy,cz
local step_key, remaining, held = nil,0,{}
local sample, last_seq, last_change, travel_id, control_ok, reference_yaw
local session_off,recenter_pending=false,false
local walking_camera,align_pending,aligned_id=false,false,nil
local mouse_delta_ok,mouse_samples,mouse_x=false,0,0
local next_limits,limit,screen_pct=0,nil,nil
local screen_presets={[60]=true,[75]=true,[85]=true,[90]=true,[100]=true}
local original_scale,owned_scale,scale_before,scale_writes=nil,nil,nil,0
local function restoreScale()
    if not owned_scale then return end
    local var=uevr.api:get_console_manager():find_variable("r.ScreenPercentage")
    if not var then return end
    if not finite(var:get_float()) then return end
    if math.abs(var:get_float()-owned_scale)<0.1 then
        var:set_float(original_scale)
        if not (math.abs(var:get_float()-original_scale)<0.1) then return end
    end
    screen_pct=var:get_float()
    original_scale,owned_scale=nil,nil
end
local original_fps,owned_fps
local profile={runtime="OpenVR"}
local function restoreFPS()
    if not original_fps then return end
    local var=uevr.api:get_console_manager():find_variable("t.MaxFPS")
    if not var then return end
    if not finite(var:get_float()) then return end
    if math.abs(var:get_float()-owned_fps)<0.1 then
        var:set_float(original_fps)
        if not (math.abs(var:get_float()-original_fps)<0.1) then return end
    end
    limit=var:get_float()
    original_fps,owned_fps=nil,nil
end
local function check_limits(can_scale)
    local m=uevr.api:get_console_manager()
    local fps=m:find_variable("t.MaxFPS")
    if fps then
        local n=fps:get_float()
        if cfg.player_input and (cfg.quest_75_72 or profile.eye) then
            local cap=cfg.quest_max_fps
            if profile.eye then cap=tonumber(profile.fps) end
            if cap and can_scale and active and tracked and not walking_camera and finite(n) and math.abs(n-cap)>=0.1 then
                original_fps,owned_fps=original_fps or n,cap
                fps:set_float(cap)
            end
        elseif n<=0 or n>30 then fps:set_float(30) end
        limit=fps:get_float()
    end
    local scale=m:find_variable("r.ScreenPercentage")
    if not scale then return end
    screen_pct=scale:get_float()
    if profile.eye then return end
    if not can_scale or not cfg.player_input or not (cfg.vr_dlss65 or cfg.quest_75_72) or walking_camera or not active or not tracked then return end
    local dlss=m:find_variable("r.NGX.DLSS.Enable")
    if not dlss or dlss:get_int()~=1 then return restoreScale() end
    local target=cfg.quest_75_72 and cfg.quest_screen_pct or 65
    local fallback=math.abs(screen_pct-50)<0.1 or (cfg.quest_75_72 and math.abs(screen_pct-65)<0.1)
    -- Adopt a known preset on entry. Leave later manual console overrides alone.
    if cfg.quest_75_72 and not owned_scale and math.abs(screen_pct-target)>=0.1 then
        fallback=fallback or screen_presets[screen_pct]
    end
    if fallback and limit and limit>0 and limit<=(cfg.quest_75_72 and cfg.quest_max_fps or 30) then
        scale_before=screen_pct
        original_scale,owned_scale=original_scale or scale_before,target
        scale:set_float(target)
        screen_pct=scale:get_float()
        if math.abs(screen_pct-target)<0.1 then
            scale_writes=scale_writes+1
        end
    end
end
local last_home,home_epoch,home_down
local previous_stop,stop_dt,tick_dt,stop_tick,stop_count="none",0,0,0,0
local motion,last_collision={},{}
local sync_failures=0
local function brake(why)
    if why~="acquiring" then previous_stop,stop_dt,stop_tick,stop_count=why,tick_dt,ticks,stop_count+1 end
    moving,ready,reason,step_key,remaining,sample = false,false,why,nil,0,nil
end
local function release(why)
    brake(why)
    active,tracked = false,false
end
local function tourOpen(name,mode)
    return io.open("WVT/"..name,mode)
end
local function read(name)
    local f = tourOpen(name,"rb")
    if not f then return nil end
    local data = f:read(4097)
    f:close()
    if data and #data<=4096 then return (data:gsub("^\239\187\191","")) end
end
-- The eye connector writes a per-game override. It never changes the saved
-- OpenVR profile, and its settings are ignored on the next game generation.
local capsule={state="idle",session=read("fp_capsule_session.txt"),next=0}
local limits = {eye_height={-300,300},fly_speed={50,1200},snap_turn_deg={0,180},
    mouse_sens_x={0,10},mouse_sens_y={0,10},sim_hmd_pitch_deg={-90,90}}
local spectator_target, spectator_applied, spectator_original
local function reload()
    local data=read("fp_config.txt")
    if not (data=="enabled=1\r\nfly_enabled=1\r\nplayer_input=1\r\nrelative_mouse=1\r\nmouse_pitch_enabled=0\r\nmouse_sync_enabled=1\r\nsnap_turn_deg=0\r\nquest_75_72=1\r\nquest_screen_pct=90\r\nquest_max_fps=144\r\ndesktop_spectator=1\r\nfly_speed=350" or data=="enabled=1\r\nfly_enabled=1\r\nplayer_input=1\r\nrelative_mouse=1\r\nmouse_pitch_enabled=0\r\nmouse_sync_enabled=1\r\nsnap_turn_deg=0\r\nquest_75_72=1\r\nquest_screen_pct=90\r\nquest_max_fps=144\r\ndesktop_spectator=1\r\nfly_speed=910" or data=="enabled=1\r\nfly_enabled=1\r\nplayer_input=1\r\nrelative_mouse=1\r\nmouse_pitch_enabled=0\r\nmouse_sync_enabled=1\r\nsnap_turn_deg=0\r\nquest_75_72=1\r\nquest_screen_pct=90\r\nquest_max_fps=144\r\ndesktop_spectator=1\r\nfly_speed=1200") then
        last_config=nil
        cfg.enabled,cfg.fly_enabled=false,false
        return
    end
    if data==last_config then return end
    local player_input=cfg.player_input
    cfg.player_input,cfg.relative_mouse,cfg.vr_dlss65,cfg.quest_75_72=false,false,false,false
    cfg.quest_screen_pct,cfg.quest_max_fps=75,72
    local desktop
    last_config=data
    local pitch_enabled=false
    if profile.eye then data=data.."\n"..profile.controls end
    for line in data:gmatch("[^\r\n]+") do
        local key,value=line:match("^%s*([a-z_0-9]+)%s*=%s*(%S+)%s*$")
        local n=tonumber(value)
        if key=="mouse_pitch_enabled" then
            pitch_enabled=value=="1" or value=="true"
        elseif key=="desktop_spectator" and (value=="0" or value=="1") then
            desktop=value=="1" and "true" or "false"
        elseif key=="quest_screen_pct" then
            if screen_presets[n] then cfg.quest_screen_pct=n end
        elseif key=="quest_max_fps" then
            if n==72 or n==144 then cfg.quest_max_fps=n end
        elseif type(cfg[key])=="boolean" and (value=="0" or value=="1" or value=="false" or value=="true") then
            local flag=value=="1" or value=="true"
            if flag~=cfg[key] then brake("reconfiguring") end
            cfg[key]=flag
        elseif finite(n) then
            local range=limits[key]
            if range then cfg[key]=clamp(n,range[1],range[2])
            elseif key=="sim_hmd_yaw_deg" then cfg[key]=norm(n) end
        end
    end
    if profile.eye then desktop=nil end
    if desktop~=spectator_target then
        spectator_target,spectator_applied=desktop,false
    end
    -- Dropping the opt-in must also clear any pitch accumulated before reload.
    cfg.mouse_pitch_enabled=pitch_enabled
    if not cfg.player_input then cfg.relative_mouse=false end
    if player_input~=cfg.player_input then brake("reconfiguring") end
    if cfg.player_input then
        cfg.mouse_pitch_enabled=false
        cfg.sim_hmd_yaw_deg,cfg.sim_hmd_pitch_deg=0,0
        step_key,remaining=nil,0
    end
    if not cfg.mouse_pitch_enabled then mouse_pitch=0 end
end

local function runtimeName()
    local vr=uevr.params.vr
    if not vr.is_runtime_ready() then return "unready" end
    local xr,ov=vr.is_openxr(),vr.is_openvr()
    if xr==true and ov==false then return "OpenXR" end
    if ov==true and xr==false then return "OpenVR" end
    return "unknown"
end
-- PICO cold start only. While the early view hook is still being discovered,
-- use UEVR's Present synchronization path. Never override a custom mode.
local bootstrap = {state="idle",started=os.clock()}
local function bootstrapSync(now)
    if profile.eye then bootstrap.state="skip"; return end
    local b,vr,key=bootstrap,uevr.params.vr,"VR_SynchronizationMode"
    if b.state=="idle" then
        local stamp=tonumber(read("fp_pico_start.txt"))
        if not stamp or math.abs(os.time()-stamp)>120 or callbacks>0 then b.state="skip"; return end
        b.state="pending"
    end
    if b.state=="pending" then
        if session_off or not cfg.enabled then b.state="skip"; return end
        if callbacks>0 or now-b.started>12 then b.state="skip"; return end
        if not vr.is_openvr() or vr.is_openxr() then return end
        if vr:get_mod_value(key)~="0" then b.state="custom"; return end
        b.state="late"
        vr.set_mod_value(key,"1")
    end
    if b.state=="late" then
        local current=vr:get_mod_value(key)
        if current=="0" then b.state="restored"; return end
        if current~="1" then return end
        if session_off or not cfg.enabled or (healthy_ticks>=30 and applied>=30) or now-b.started>30 then
            vr.set_mod_value(key,"0")
            if vr:get_mod_value(key)=="0" then b.state="restored" end
        end
    end
end
-- Apply UE's Medium scalability groups in the live tour only. Never write the
-- user's saved game settings, or overwrite a change made during the tour.
local post={name="sg.PostProcessQuality"}
local shadow={name="sg.ShadowQuality"}
local function qualityGroup(group,enable)
    if not enable and not group.entered then return end
    local var=uevr.api:get_console_manager():find_variable(group.name)
    if not var then group.state="unavailable"; return end
    local value=var:get_int()
    if not finite(value) or value<0 or value>4 then group.state="unavailable"; return end
    group.actual=value
    if enable then
        if not group.entered then
            group.entered=true
            if value~=1 then
                group.original=value
                var:set_int(1)
                group.actual=var:get_int()
            end
            group.state=group.actual==1 and "medium" or "unconfirmed"
        elseif value~=1 then
            group.original=nil
            if group.state=="medium" then group.state="external" end
        end
    else
        if group.original and value==1 then
            var:set_int(group.original)
            group.actual=var:get_int()
            if group.actual~=group.original then group.state="restore_pending"; return end
        end
        group.original,group.entered,group.state=nil,nil,"released"
    end
end
local function setTourQuality(enable)
    for _,group in ipairs({post,shadow}) do
        if not pcall(qualityGroup,group,enable) then group.state="unavailable" end
    end
end
-- Only the live first-person profile owns the root capsule. Keep its
-- unscaled size across Lua reloads in this game, never across processes.
local function boostFactor()
    if cfg.player_input then
        if cfg.fly_speed==910 then return 3500/910 end
        if cfg.fly_speed==1200 then return 4600/1200 end
    end
    return 2.5
end
local function capsuleSize(want)
    local c=capsule
    local pawn=uevr.api:get_local_pawn(0)
    if not pawn or not pawn:get_class():get_full_name():lower():find("unit_player_",1,true) then return end
    local root=pawn.RootComponent or pawn:K2_GetRootComponent()
    if not root then return end
    local key=c.session.." "..tostring(root:get_address())
    local radius,half=root:GetUnscaledCapsuleRadius(),root:GetUnscaledCapsuleHalfHeight()
    if not (finite(radius) and finite(half) and radius>0 and half>=radius) then return end
    if key~=c.key then
        c.key,c.radius,c.half=key,nil,nil
        local stored=read("fp_capsule_original.txt") or ""
        local id,r,h=stored:match("^(.-) ([%d.]+) ([%d.]+)$")
        r,h=tonumber(r),tonumber(h)
        if id==key and r and h and r>0 and h>=r then c.radius,c.half=r,h end
    end
    if not c.radius then
        if not want then c.state="idle"; return end
        local f=assert(tourOpen("fp_capsule_original.txt","wb"))
        local ok=f:write(("%s %.6f %.6f"):format(key,radius,half))
        assert(f:close() and ok)
        c.radius,c.half=radius,half
    end
    local function matches(scale)
        return math.abs(radius-c.radius*scale)<.01 and math.abs(half-c.half*scale)<.01
    end
    if not matches(1) and not matches(.7) then c.state="external_size"; return end
    local scale=want and .7 or 1
    if not matches(scale) then
        root:SetCapsuleSize(c.radius*scale,c.half*scale,true)
        radius,half=root:GetUnscaledCapsuleRadius(),root:GetUnscaledCapsuleHalfHeight()
    end
    c.actual_r,c.actual_h=radius,half
    c.state=matches(scale) and (want and "scaled" or "restored") or "unconfirmed"
end
local function updateCapsule(now,stable,fly)
    if not capsule.session or not capsule.session:match("^%d+$") then return end
    local want=cfg.player_input and cfg.enabled and cfg.fly_enabled and not paused and not session_off
        and not walking_camera and stable and fly and active and tracked and runtimeName()==profile.runtime
    if capsule.want==want and now<capsule.next then return end
    capsule.want,capsule.next=want,now+.5
    capsule.state="unavailable"
    if not pcall(capsuleSize,want) then capsule.state="unsupported" end
end
local menu={open=false,changes=0}
local function menuOpen()
    return uevr.params.functions and uevr.params.functions.is_drawing_ui and uevr.params.functions.is_drawing_ui() or false
end
local function healthFields(fields)
    fields.health_state=errors==0 and "clean" or (healthy_ticks>=30 and "recovered" or "degraded")
    fields.last_error_tick,fields.last_error_reason=last_error_tick,last_error_reason
    fields.healthy_ticks,fields.healthy_ms=healthy_ticks,health.ms or 0
    fields.observed,fields.staged,fields.bootstrap_sync=observed,staged,bootstrap.state
    fields.eye_session,fields.eye_fps=profile.eye,profile.fps
    fields.menu_open,fields.menu_changes=menu.open,menu.changes
end
local function report(now)
    if now<next_report then return end
    next_report=now+0.04
    local fmt="%.3f,%.3f,%.3f"
    local runtime_ok,runtime=pcall(runtimeName)
    if runtime_ok and runtime=="unready" then spectator_applied=false end
    local fields={version=4.3,
        restored=session_off and bootstrap.state~="late" and spectator_original==nil and not original_fps and not owned_scale and not post.entered and not shadow.entered
            and (not capsule.radius or capsule.state=="restored"),quest_75_72=cfg.quest_75_72,quest_screen_pct=cfg.quest_screen_pct,quest_max_fps=cfg.quest_max_fps,relative_mouse=cfg.relative_mouse,player_input=cfg.player_input,runtime=runtime_ok and runtime or "unknown",sync_failures=sync_failures,
        spectator_target=spectator_target or "-",spectator_sync=spectator_target and (spectator_applied and "confirmed" or "pending") or "off",
        walking_camera=walking_camera,
        max_fps=limit,screen_percentage=screen_pct,scale_before=scale_before,scale_writes=scale_writes,
        post_process_quality=post.actual,shadow_quality=shadow.actual,
        post_process_state=post.state or "idle",shadow_state=shadow.state or "idle",
        aligned_view=aligned_id or "-",mouse_delta_ok=mouse_delta_ok,mouse_samples=mouse_samples,mouse_x=mouse_x,
        ready=ready,collision_state=motion.collision_state or "idle",previous_stop=previous_stop,stop_dt=stop_dt,stop_tick=stop_tick,stop_count=stop_count,tick_dt=tick_dt, active=active,reason=reason,paused=paused,tracking=tracked,
        keysMask=sample and sample.mask or "-",
        flight_owner=not staged and not session_off and not walking_camera and cfg.enabled and cfg.fly_enabled,fly_enabled=cfg.fly_enabled,fly_speed=cfg.fly_speed,
        shift_speed=cfg.fly_speed*boostFactor(),capsule_state=capsule.state,
        capsule_original_radius=capsule.radius,capsule_original_half=capsule.half,
        capsule_radius=capsule.actual_r,capsule_half=capsule.actual_h,
        eye_height=cfg.eye_height,mouse_sync_enabled=cfg.mouse_sync_enabled,panel_open=cfg.panel_open,
        pawn_pos=active and fmt:format(px,py,pz) or "-",
        applied_cam_pos=active and fmt:format(cx,cy,cz) or "-",
        base_yaw=base_yaw or "-",mouse_yaw=mouse_yaw,mouse_pitch=mouse_pitch,mouse_pitch_enabled=cfg.mouse_pitch_enabled,
        hmd_yaw=hmd_yaw,hmd_pitch=hmd_pitch,hmd_roll=hmd_roll,
        sim_hmd_yaw=cfg.sim_hmd_yaw_deg,sim_hmd_pitch=cfg.sim_hmd_pitch_deg,
        final_yaw=final_yaw,final_pitch=final_pitch,move_yaw=final_yaw,control_synced=control_ok==true,
        moving=moving,callbacks=callbacks,applied=applied,tick_count=ticks,errors=errors,timestamp=os.time()}
    healthFields(fields)
    for k,v in pairs(motion) do fields[k]=v end
    for k,v in pairs(last_collision) do fields["last_"..k]=v end
    local lines={}
    for k,v in pairs(fields) do lines[#lines+1]=k.."="..tostring(v).."\n" end
    local f=assert(tourOpen("uevr_fp_status.txt","wb"))
    local ok=f:write(table.concat(lines))
    assert(f:close() and ok)
end

local function pose()
    local vr=uevr.params.vr
    if vr.is_runtime_ready and not vr.is_runtime_ready() then return end
    if vr.is_hmd_active and not vr.is_hmd_active() then return end
    local pos,q=UEVR_Vector3f.new(),UEVR_Quaternionf.new()
    if vr.get_pose(vr.get_hmd_index(),pos,q)==false then return end
    if not (finite(pos.x) and finite(pos.y) and finite(pos.z)) then return end
    local w,x,y,z=q.w,q.x,q.y,q.z
    if vr.get_rotation_offset then
        local o=UEVR_Quaternionf.new()
        if vr.get_rotation_offset(o)==false then return end
        local a,b,c,d=o.w,o.x,o.y,o.z
        w,x,y,z=a*w-b*x-c*y-d*z,a*x+b*w+c*z-d*y,a*y-b*z+c*w+d*x,a*z+b*y-c*x+d*w
    end
    -- offset * raw, OpenVR (-Z,X,Y) -> UE (forward,right,up).
    local n=w*w+x*x+y*y+z*z
    if not finite(n) or n<0.5 or n>1.5 then return end
    local f,r,u=w*w+z*z-x*x-y*y,-2*(x*z+w*y),2*(w*x-y*z)
    local horizontal=math.sqrt(f*f+r*r)
    if horizontal>0.02*n then
        hmd_yaw=norm(math.deg(atan2(r,f)))
        hmd_roll=norm(math.deg(atan2(-2*(x*y+w*z),w*w+y*y-x*x-z*z)))
    end
    hmd_pitch=math.deg(atan2(u,horizontal))
    return true
end

local function player()
    local pawn=uevr.api:get_local_pawn(0)
    if not pawn then return release("no_pawn") end
    local class=pawn:get_class()
    if not class or not class:get_full_name():lower():find("unit_player_",1,true) then
        return release("other_pawn")
    end
    local loc=pawn:K2_GetActorLocation()
    if not loc or not (finite(loc.X) and finite(loc.Y) and finite(loc.Z)) then
        return release("invalid_location")
    end
    local id=tostring(pawn:get_address())..":"..pawn:get_full_name()
    if id~=identity or (px and ((loc.X-px)^2+(loc.Y-py)^2+(loc.Z-pz)^2>=500^2)) then
        release("rebind")
        identity,px,py,pz=id,loc.X,loc.Y,loc.Z
    end
    return pawn,loc
end
local function stereo(device,index,scale,position,rotation)
    callbacks,last_view=callbacks+1,os.clock()
    if session_off or not cfg.enabled or paused then return release(paused and "paused" or "disabled") end
    local pawn,loc=player()
    if not pawn then return end
    -- Observe the real stereo stream without moving the camera into a visible pawn.
    -- This is a bootstrap receipt only. Never count an observation as a write.
    if staged then
        if finite(rotation.y) then observed=observed+1 end
        return
    end
    -- Seed once. On resume/rebind the incoming rotation may already include HMD.
    if not base_yaw then
        if not finite(rotation.y) then return release("invalid_base") end
        base_yaw=norm(rotation.y)
        reference_yaw=base_yaw
    end
    px,py,pz=loc.X,loc.Y,loc.Z
    cx,cy,cz=px,py,pz+cfg.eye_height
    position.x,position.y,position.z=cx,cy,cz
    -- N3_Safe: DecoupledPitch=false preserves this base. UEVR then multiplies
    -- by the tracked HMD and eye transforms once, after this early callback.
    rotation.x,rotation.y,rotation.z=walking_camera and 0 or mouse_pitch,norm(base_yaw+mouse_yaw),0
    if not active then brake("acquiring") end
    applied,active=applied+1,true
end

-- The unattended heartbeat uses matching sequence numbers and zero deltas/mask.
-- Keep parsing legacy samples and reject stale or torn writes.
local function inputSample(now)
    local data=read("fp_guard_state.txt") or ""
    local seq,stamp,epoch,focus,enabled,x,y,suffix=data:match("^(%d+) (%d+) (%d+) ([01]) ([01]) (%-?%d+) (%-?%d+) ([%d ]+)\n *$")
    if not seq or math.abs(os.time()-tonumber(stamp))>1 then return end
    local mask,tail=suffix:match("^(%d+) (%d+)$")
    if not tail then tail=suffix:match("^(%d+)$") end -- v1 only
    mask=tonumber(mask)
    if seq~=tail or (mask and mask>1023) or #x>20 or #y>20 or #seq>19 then return end
    if last_seq~=seq then last_seq,last_change=seq,now end
    if now-last_change>0.10 or focus~="1" or enabled~="1" then return end
    return {epoch=epoch,x=tonumber(x),y=tonumber(y),mask=mask,home=math.floor(tonumber(seq)/4294967296)}
end
local function helper()
    local state=read("fp_helper_state.txt")
    if not state then return not cfg.player_input and travel_id==nil end
    local stamp,id,fly,travel,floor,mode=state:match("^(%d+) (%d+) ([01]) ([01]) (%S+)%s*([01%-]?)")
    if not stamp or math.abs(os.time()-tonumber(stamp))>2 then return false end
    if mode=="0" and not session_off then
        base_yaw,mouse_yaw,mouse_pitch=nil,0,0
        release("disabled")
    end
    session_off=mode=="0"
    if session_off then capsule.confirmed=false end
    walking_camera=mode=="1" and fly=="0"
    if walking_camera or cfg.player_input then mouse_pitch=0 end
    if travel_id~=id then
        travel_id=id
        align_pending,aligned_id=mode=="1" and not profile.eye,nil
        brake("travel")
    end
    return travel=="0",fly=="1",tonumber(floor),mode
end
local function turn(yaw,pitch)
    mouse_yaw=norm(mouse_yaw+yaw)
    mouse_pitch=not walking_camera and cfg.mouse_pitch_enabled and clamp(mouse_pitch+pitch,-80,80) or 0
end
local function recenter()
    -- Align current physical heading to the initial world reference.
    base_yaw=norm(reference_yaw-hmd_yaw-cfg.sim_hmd_yaw_deg)
    mouse_yaw,mouse_pitch=0,0
    step_key,remaining,recenter_pending=nil,0,false
end
local bits={W=1,S=2,A=4,D=8,Space=16,LeftCtrl=32,RightCtrl=32,C=32,
    LeftShift=64,RightShift=64,Home=128,LeftArrow=256,RightArrow=512}
local function key(name)
    local bit=bits[name]
    if bit and sample and sample.mask~=nil then return math.floor(sample.mask/bit)%2==1 end
    return false
end
local function edge(name)
    local down=key(name)
    local pressed=down and not held[name]
    held[name]=down
    return pressed
end
local function frame()
    local now=os.clock()
    local open=menuOpen()
    if open~=menu.open then menu.open,menu.changes=open,menu.changes+1 end
    if bootstrap.state=="idle" or bootstrap.state=="pending" or bootstrap.state=="late" then
        if not pcall(bootstrapSync,now) and bootstrap.state~="late" then bootstrap.state="unsupported" end
    end
    if not cfg.player_input and edge("F8") then paused=not paused; release(paused and "paused" or "waiting") end
    if not last_view or now-last_view>=0.60 then release("no_stereo_callback") end
    report(now)
end
local function axes(dt)
    local function down(k)
        if step_key then return step_key==k end
        if k=="SPACE" then return key("Space") end
        if k=="CTRL" then return key("LeftCtrl") or key("RightCtrl") or key("C") end
        return key(k)
    end
    local function axis(a,b) return (down(a) and 1 or 0)-(down(b) and 1 or 0) end
    local f,r,z=axis("W","S"),axis("D","A"),axis("SPACE","CTRL")
    local boost=1
    if step_key then
        dt=math.min(dt,remaining)
        remaining=remaining-dt
        if remaining<1e-9 then step_key=nil end
    elseif key("LeftShift") or key("RightShift") then boost=boostFactor() end
    return f,r,z,cfg.fly_speed*boost*dt/math.max(1,math.sqrt(f*f+r*r+z*z))
end
local function faceViewpoint(loc)
    align_pending=false
    for line in (read("fp_headings.txt") or ""):gmatch("[^\r\n]+") do
        local id,x,y,z,yaw=line:match("^(%d+) (%S+) (%S+) (%S+) (%S+)$")
        x,y,z,yaw=tonumber(x),tonumber(y),tonumber(z),tonumber(yaw)
        if finite(x) and finite(y) and finite(z) and finite(yaw)
            and (loc.X-x)^2+(loc.Y-y)^2+(loc.Z-z)^2<500^2 then
            aligned_id,reference_yaw=id,norm(yaw)
            recenter()
            return
        end
    end
end
local function nativeMouse()
    -- GetControlRotation may be forced to zero by the game. It is never input.
    local pc=uevr.api:get_player_controller(0)
    local x,y={},{}
    pc:GetInputMouseDelta(x,y)
    if finite(x.result) then
        mouse_delta_ok,mouse_x=true,x.result
        if mouse_x~=0 then
            mouse_samples=mouse_samples+1
            turn(mouse_x*cfg.mouse_sens_x,0)
        end
    end
end
local function syncControl(pawn)
    local pc=uevr.api:get_player_controller(0) or pawn.Controller
    if not pc then return false end
    return pc:SetControlRotation({Pitch=final_pitch,Yaw=final_yaw,Roll=0})~=false
end
local function distance(x,y,z) return math.sqrt(x*x+y*y+z*z) end
local function vector(x,y,z) return ("%.6f,%.6f,%.6f"):format(x,y,z) end
-- UEVR may expose reflected fields directly or through a StructObject getter.
local function field(obj,key)
    local ok,value=pcall(function() return obj[key] end)
    if ok and type(value)=="function" then ok,value=pcall(value,obj) end
    if ok and value~=nil then return value end
    local got,v=pcall(function() return obj:get_property(key) end)
    if got then return v end
    return nil,not ok
end
local function flag(v)
    if v==true or v==1 then return true end
    if v==false or v==0 then return false end
end
local function wallNormal(hit,out)
    local h=out
    if h==nil then h=hit end
    local wrapped=field(h,"result")
    if wrapped~=nil then h=wrapped end
    local block=field(h,"bBlockingHit")
    local n=field(h,"ImpactNormal")
    if n==nil then n=field(h,"Normal") end
    if block==nil and n==nil then return nil,"hit_format_unsupported" end
    if block==nil then return nil,"missing_blocking_hit" end
    if flag(block)~=true then return nil,"not_blocking_hit" end
    local raw,failed=field(h,"bStartPenetrating")
    local pen=flag(raw)
    if failed or (raw~=nil and pen==nil) then return nil,"invalid_penetration_flag" end
    if pen then return nil,"initial_penetration" end
    local x,y,z=field(n,"X"),field(n,"Y"),field(n,"Z")
    if not (finite(x) and finite(y) and finite(z)) then return nil,"invalid_normal" end
    -- Reject malformed vectors before normalizing, and never climb a slope.
    local len=distance(x,y,z)
    if not finite(len) or math.abs(len-1)>0.01 then return nil,"invalid_normal" end
    if math.abs(z)>0.1 then return nil,"non_wall_normal" end
    local planar=distance(x,y,0)
    return x/planar,y/planar
end
local function sweep(pawn,loc)
    local hit={}
    local result,out=pawn:K2_SetActorLocation(loc,true,hit,false)
    local actual=pawn:K2_GetActorLocation()
    if not actual or not (finite(actual.X) and finite(actual.Y) and finite(actual.Z)) then
        brake("invalid_location")
        return
    end
    return actual,result,hit,out
end
local function movePart(pawn,loc,dx,dy,dz,horizontal)
    local x,y,z=loc.X,loc.Y,loc.Z
    local tx,ty,tz=x+dx,y+dy,z+dz
    loc.X,loc.Y,loc.Z=tx,ty,tz
    local a,result,hit,out=sweep(pawn,loc)
    if not a then return end
    local ax,ay,az=a.X,a.Y,a.Z
    local used=distance(ax-x,ay-y,az-z)
    local rx,ry,rz=tx-ax,ty-ay,tz-az
    local budget=math.max(0,distance(dx,dy,dz)-used)
    local eps=0.0001
    moving=moving or used>0
    local trace={move_tick=ticks,move_from=vector(x,y,z),move_target=vector(tx,ty,tz),
        sweep_after=vector(ax,ay,az),sweep_result=tostring(result),sweep_cm=used,
        sweep_remaining=vector(rx,ry,rz),slide_budget_cm=budget,collision_normal="-"}
    motion=trace
    local state="clear"
    if horizontal and az~=z then
        state="unexpected_z"
    elseif distance(rx,ry,rz)>eps or result==false then
        state=horizontal and "blocked_wall" or "blocked_vertical"
        local ok,nx,ny=pcall(wallNormal,hit,out)
        if horizontal and (not ok or not nx) then
            trace.hit_diagnostic=ok and ny or "hit_format_unsupported"
        end
        if horizontal and ok and nx then
            trace.collision_normal=vector(nx,ny,0)
            local dot=rx*nx+ry*ny
            local sx,sy=rx-dot*nx,ry-dot*ny
            local len=distance(sx,sy,0)
            if dot < -eps and len>eps and budget>eps then
                local scale=math.min(1,budget/len)
                a.X,a.Y,a.Z=ax+sx*scale,ay+sy*scale,az
                local b,res=sweep(pawn,a)
                if not b then return end
                trace.slide_result=tostring(res)
                local slide=distance(b.X-ax,b.Y-ay,b.Z-az)
                used=used+slide
                ax,ay,az=b.X,b.Y,b.Z
                if az~=z then state="unexpected_z"
                elseif slide>eps then state="sliding"; moving=true end
            end
        end
    end
    if state=="unexpected_z" then
        -- One swept correction at the observed XY only. Never teleport or step up.
        trace.z_before,trace.z_unexpected=z,az
        pcall(function()
            local target=pawn:K2_GetActorLocation()
            target.X,target.Y,target.Z=ax,ay,z
            pawn:K2_SetActorLocation(target,true,{},false)
        end)
        -- Read back independently even when the binding throws after moving.
        local valid,bx,by,bz=pcall(function()
            local after=pawn:K2_GetActorLocation()
            assert(finite(after.X) and finite(after.Y) and finite(after.Z))
            return after.X,after.Y,after.Z
        end)
        if valid then
            used=used+distance(bx-ax,by-ay,bz-az)
            ax,ay,az=bx,by,bz
        end
        trace.z_after=valid and az or "unknown"
        trace.z_recovered=valid and az==z or false
        if not trace.z_recovered then
            trace.height_warning="height_offset_unresolved"
            recordError("height_offset_unresolved")
        end
    end
    trace.move_after=vector(ax,ay,az)
    trace.moved_cm=used
    trace.move_remaining=vector(tx-ax,ty-ay,tz-az)
    trace.collision_state=state
    if state~="clear" then
        last_collision=trace
        if state=="unexpected_z" then return brake(state) end
        reason=state
        -- Cancel a timed test command, but keep live guard samples and readiness.
        if state~="sliding" then step_key,remaining=nil,0; return end
    end
    return true
end
-- A runtime reset can clear the desktop view after the launcher wrote config.txt.
-- Apply once on entry, leaving manual changes during flight alone.
local function syncSpectator()
    local vr=uevr.params.vr
    local key="VR_DesktopRecordingFix_V2"
    if runtimeName()~="OpenVR" then return end
    local current=vr:get_mod_value(key)
    if current~="true" and current~="false" then return end
    spectator_original=spectator_original or current
    if current~=spectator_target then
        vr.set_mod_value(key,spectator_target)
    end
    spectator_applied=vr:get_mod_value(key)==spectator_target
end
local function restoreSpectator()
    if spectator_original==nil then return end
    spectator_applied=false
    local vr,key=uevr.params.vr,"VR_DesktopRecordingFix_V2"
    if vr:get_mod_value(key)~=spectator_original then
        vr.set_mod_value(key,spectator_original)
    end
    if vr:get_mod_value(key)==spectator_original then spectator_original=nil end
end
local spectator_retry
local function updateProfile(now,can_scale)
    local leaving=session_off or not cfg.enabled or not cfg.player_input or walking_camera
    if leaving then pcall(restoreSpectator) end
    local live=not leaving and cfg.fly_enabled and cfg.quest_75_72 and not paused
    if not live and (post.entered or shadow.entered) then setTourQuality(false) end
    if original_fps and (leaving or not (cfg.quest_75_72 or profile.eye)) then pcall(restoreFPS) end
    local target=cfg.quest_75_72 and cfg.quest_screen_pct or (cfg.vr_dlss65 and 65)
    if owned_scale and (leaving or owned_scale~=target) then
        pcall(restoreScale)
    end
    if not session_off and cfg.enabled and now>=next_limits and uevr.api.get_console_manager then
        next_limits=now+3
        if live and can_scale and active and tracked and runtimeName()=="OpenVR" then setTourQuality(true) end
        local retry=tonumber(read("fp_spectator_retry.txt"))
        if retry and retry~=spectator_retry and math.abs(os.time()-retry)<8 and spectator_target=="true" then
            spectator_retry,spectator_applied=retry,false
        end
        if not leaving and can_scale and active and tracked and spectator_target
            and not spectator_applied and not menuOpen() then
            pcall(syncSpectator)
        end
        pcall(check_limits,can_scale)
    end
end
local function flightConfirmed()
    if not capsule.confirmed then
        -- An attached backend can predate the launcher. Bind only before the
        -- first scale, never rebase an already scaled capsule after a retry.
        if not capsule.radius then
            local id=read("fp_capsule_session.txt")
            if id and id:match("^%d+$") then capsule.session=id end
        end
        if not capsule.session then return false end -- profiles outside the live launcher
        capsule.confirmed=read("fp_flight_ok.txt")==capsule.session
    end
    return capsule.confirmed
end
local function prepareFlight(now)
    local stable,fly,floor,mode=helper()
    if not session_off and (not cfg.enabled or not cfg.fly_enabled or not cfg.player_input or not cfg.relative_mouse or not cfg.quest_75_72) then
        updateCapsule(now,false,false)
        updateProfile(now,false)
        staged=true
        release("missing_player_config")
        return nil
    end
    local live=true
    staged=live and not session_off and not walking_camera and
        (mode~="1" or not fly or read("fp_viewguard.enabled")~="1" or not flightConfirmed()
         or runtimeName()~=profile.runtime)
    if staged then
        release("waiting_for_purefp")
        updateCapsule(now,false,false)
        pcall(restoreSpectator)
        pcall(restoreFPS)
        pcall(restoreScale)
        setTourQuality(false)
        if not last_view or now-last_view>=.60 then reason="no_stereo_callback"
        elseif not mode or not stable then reason="helper_missing"
        elseif not paused and cfg.enabled then tracked=pose()==true end
        return nil
    end
    updateCapsule(now,stable,fly)
    updateProfile(now,stable and fly)
    return true,stable,fly,floor
end
local function tick(engine,dt)
    motion={}
    tick_dt=dt
    ticks,moving,control_ok=ticks+1,false,false
    local now=os.clock()
    reload()
    local proceed,stable,fly,floor=prepareFlight(now)
    if not proceed then return end
    if session_off or not cfg.enabled or paused or not active or not last_view or now-last_view>=0.60 then
        return release((session_off or not cfg.enabled) and "disabled" or paused and "paused" or "waiting_for_view")
    end
    local pawn,loc=player()
    if not pawn or not active then return end
    tracked=pose()==true
    local input=inputSample(now)
    -- A player heartbeat always has a mask. Never fall back to ImGui on loss.
    if cfg.player_input and input and (not input.mask or input.mask>255) then input=nil end
    local stop
    if cfg.player_input and fly==nil then stop="helper_missing"
    elseif not tracked then stop="tracking_lost"
    elseif not stable then stop="travel"
    elseif cfg.panel_open or menuOpen() then stop="panel"
    elseif not input then stop="unfocused_or_guard_off"
    elseif not finite(dt) or dt<=0 or dt>=2.0 then stop="invalid_dt" end
    if not stop and dt>=0.20 then dt=0.05 end
    -- Keep Home independent of the movement gate. A tap during travel or a
    -- bad pose is applied on the next valid pose, even if already released.
    if input and input.mask~=nil then
        local down=math.floor(input.mask/128)%2==1
        if (down and (not home_down or home_epoch~=input.epoch))
            or (home_epoch==input.epoch and last_home~=input.home) then recenter_pending=true end
        last_home,home_epoch,home_down=input.home,input.epoch,down
    end
    if stop then
        recenter_pending=not cfg.player_input and recenter_pending
        brake(stop)
    elseif not sample or sample.epoch~=input.epoch or (sample.mask==nil)~=(input.mask==nil) then
        brake("acquiring")
        held.Home,held.LeftArrow,held.RightArrow=false,false,false
        sample=input
    else
        if ready and (not cfg.player_input or cfg.relative_mouse) and cfg.mouse_sync_enabled then
            local dx=input.x-sample.x
            if cfg.player_input then
                mouse_delta_ok,mouse_x=true,dx
                if dx~=0 then mouse_samples=mouse_samples+1 end
            end
            turn(dx*cfg.mouse_sens_x,-(input.y-sample.y)*cfg.mouse_sens_y)
        end
        sample=input
    end
    if sample then
        if sample.mask==nil and edge("Home") then recenter_pending=true end
        local arrow=(edge("RightArrow") and 1 or 0)-(edge("LeftArrow") and 1 or 0)
        if ready and not cfg.player_input then turn(arrow*cfg.snap_turn_deg,0) end
    end
    if align_pending and stable and tracked then faceViewpoint(loc) end
    if (walking_camera or cfg.player_input) and not cfg.relative_mouse and not stop then
        if ready and cfg.mouse_sync_enabled then
            mouse_delta_ok,mouse_x=false,0
            pcall(nativeMouse)
        end
    end
    if recenter_pending and tracked and reference_yaw then recenter() end
    final_yaw=norm(base_yaw+mouse_yaw+hmd_yaw+cfg.sim_hmd_yaw_deg)
    final_pitch=clamp(mouse_pitch+hmd_pitch+cfg.sim_hmd_pitch_deg,-85,85)
    if stop then return end
    if not ready then
        -- After focus loss / travel require release, even for opposing keys.
        ready=not (key("W") or key("A") or key("S") or key("D") or key("Space")
            or key("LeftCtrl") or key("RightCtrl") or key("C") or key("LeftShift") or key("RightShift"))
        return
    end
    local ok,result=pcall(syncControl,pawn)
    control_ok=ok and result==true
    if not control_ok then
        sync_failures=sync_failures+1
        recordError("control_sync_failed")
        return brake("control_sync_failed")
    end
    reason="applied"
    if not cfg.fly_enabled or fly==false then step_key,remaining=nil,0; return end
    local f,r,z,d=axes(dt)
    -- Legacy helper recovery only. In guarded v4 flight a released key must
    -- never cause a location write, even below the map's nominal floor.
    local support=f==0 and r==0 and sample.mask==nil and z==0 and floor and loc.Z<floor
    if f==0 and r==0 and z==0 and not support then return end
    local rad=math.rad(final_yaw)
    local c,s=math.cos(rad),math.sin(rad)
    local vx,vy=c*f-s*r,s*f+c*r
    -- Bound every swept move even when the renderer misses several frames.
    local count=math.max(1,math.ceil(dt/0.05),math.ceil(d/87.5))
    d=d/count
    for i=1,count do
        if i>1 then
            loc=pawn:K2_GetActorLocation()
            if not loc then return brake("invalid_location") end
        end
        local dz=d*z
        if support then dz=floor-loc.Z
        elseif z<0 and floor then dz=math.max(dz,math.min(0,floor-loc.Z)) end
        local moved=movePart(pawn,loc,d*vx,d*vy,dz,z==0 and not support)
        -- Derive the requested heading from the actual sweep, before wall sliding.
        if f~=0 or r~=0 then
            motion.move_yaw=norm(math.deg(atan2(vy,vx)-atan2(r,f)))
        end
        if not moved then return end
    end
end
local function healthTick(...)
    tick(...)
    local now,h=os.clock(),health
    local suspended=reason=="unfocused_or_guard_off" and not moving and not ready and not sample
    local synced=ready and control_ok and (reason=="applied" or reason=="sliding"
        or reason=="blocked_wall" or reason=="blocked_vertical")
    local waiting=staged and reason=="waiting_for_purefp"
    local valid=tracked and not paused and ticks>last_error_tick and runtimeName()==profile.runtime
        and (waiting or (active and (suspended or synced)))
    -- Skip Draw can deliver two views on one tick and none on the next.
    -- At the diagnostic 10 FPS cap, a pair spans 200 ms before jitter.
    local dc=callbacks-h.callbacks
    local dw=waiting and observed-h.observed or applied-h.applied
    local max_gap=profile.fps=="10" and .35 or .20
    if not valid or dc~=dw or waiting~=h.waiting or (h.last and now-h.last>max_gap) then
        h.since,h.last=nil,nil
    end
    if valid and dc>0 and dc==dw then
        if not h.since then h.since,h.first,h.start=now,ticks,callbacks-dc end
        h.last=now
    end
    h.ms=h.since and math.floor((h.last-h.since)*1000) or 0
    healthy_ticks=h.since and h.ms>=250 and callbacks-h.start>=8 and math.min(ticks-h.first+1,1000000) or 0
    h.callbacks,h.applied,h.observed,h.waiting=callbacks,applied,observed,waiting
end
local function guarded(fn,why)
    return function(...)
        if not pcall(fn,...) then
            recordError(why)
            release(why)
        end
    end
end
local registered=pcall(function()
    local cb=uevr.sdk.callbacks
    cb.on_early_calculate_stereo_view_offset(guarded(stereo,"stereo_error"))
    cb.on_frame(guarded(frame,"frame_error"))
    cb.on_pre_engine_tick(guarded(healthTick,"tick_error"))
    if cb.on_script_reset then cb.on_script_reset(function()
        session_off=true
        release("disabled")
        if bootstrap.state=="late" then pcall(bootstrapSync,os.clock()) end
        pcall(updateCapsule,os.clock(),false,false)
        pcall(restoreSpectator)
        pcall(restoreFPS)
        pcall(restoreScale)
        pcall(setTourQuality,false)
    end) end
end)
if not registered then
    recordError("registration_failed")
    release("registration_failed")
    pcall(report,os.clock())
end
