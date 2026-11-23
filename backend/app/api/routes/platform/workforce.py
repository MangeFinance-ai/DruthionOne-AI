"""
Workforce Operations — 11 documented endpoints.

Profiles, timesheets, leave, approvals and onboarding journeys.
Reference: https://druthion-one-docs.netlify.app/apis/workforce

  POST   /rest/v1/rpc/fn_my_profile                      Get my profile
  POST   /rest/v1/rpc/fn_update_my_profile               Update my profile
  POST   /rest/v1/rpc/fn_my_timesheet                    Get my timesheet
  POST   /rest/v1/rpc/fn_save_my_timesheet               Save my timesheet
  POST   /rest/v1/rpc/fn_team_timesheets                 Get my team's timesheets
  POST   /rest/v1/rpc/fn_pending_approvals               Get my pending approvals
  POST   /rest/v1/rpc/fn_my_leave_dashboard              Get my leave
  POST   /rest/v1/rpc/fn_wfo_team_leave_calendar         Get the team leave calendar
  POST   /rest/v1/rpc/fn_start_employee_journey          Start an onboarding or offboarding journey
  POST   /rest/v1/rpc/fn_complete_lifecycle_task         Complete a journey task
  POST   /rest/v1/rpc/fn_decide_lifecycle_task_approval  Approve or reject a journey task

This module   the routes above; each one validates its request and calls what it documents, as the user
app/api/schemas/platform/workforce.py  the request models those routes validate with, and the response shapes shown in /docs

Workforce Operations: the routes. Profiles, timesheets, leave, approvals and onboarding journeys.

Every route takes the `apikey` header and the access token (core/dependencies.py).

Each route validates its request against the reference, then calls what the reference
documents for it — a database function, a table, an Edge Function or Supabase Auth — as the
signed-in user, and returns that answer unchanged (core/upstream.py). The business logic is
the SQL and the Edge Functions the app already runs; none of it is repeated here.
"""

from fastapi import APIRouter, Depends, Request, Response

from ....core.documented import documented
from ....core.dependencies import require_access_token, require_api_key, rpc_profile
from ....core.upstream import forward
from ...schemas.platform.workforce import (
    CompleteTaskRequest,
    CompleteTaskResponse,
    DecideTaskApprovalRequest,
    DecideTaskApprovalResponse,
    MyLeaveResponse,
    MyProfileResponse,
    MyTimesheetRequest,
    MyTimesheetResponse,
    PendingApprovalsResponse,
    SaveMyTimesheetRequest,
    SaveMyTimesheetResponse,
    StartJourneyRequest,
    StartJourneyResponse,
    TeamLeaveCalendarRequest,
    TeamLeaveCalendarRow,
    TeamTimesheetsRequest,
    TeamTimesheetsRow,
    UpdateMyProfileRequest,
    UpdateMyProfileResponse,
)

router = APIRouter(tags=["Workforce Operations"], dependencies=[Depends(require_api_key), Depends(require_access_token)])


@router.post(
    "/rest/v1/rpc/fn_my_profile",
    operation_id="workforce_my_profile",
    summary="Get my profile",
    response_model=MyProfileResponse,
    dependencies=[Depends(rpc_profile("wfo"))],
    **documented("workforce/my-profile"),
)
async def my_profile(
    request: Request,
) -> Response:
    """
    Read the signed-in employee's own profile.

    Requires: My Profile: Read.
    Reference: https://druthion-one-docs.netlify.app/apis/workforce/my-profile
    """
    # The logic is wfo.fn_my_profile: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "workforce/my-profile")


@router.post(
    "/rest/v1/rpc/fn_update_my_profile",
    operation_id="workforce_update_my_profile",
    summary="Update my profile",
    response_model=UpdateMyProfileResponse,
    dependencies=[Depends(rpc_profile("wfo"))],
    **documented("workforce/update-my-profile"),
)
async def update_my_profile(
    request: Request,
    body: UpdateMyProfileRequest,
) -> Response:
    """
    Change the signed-in employee's own details. Fields you may not change are refused.

    Requires: My Profile: Update.
    Reference: https://druthion-one-docs.netlify.app/apis/workforce/update-my-profile
    """
    # The logic is wfo.fn_update_my_profile: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "workforce/update-my-profile", body=body)


@router.post(
    "/rest/v1/rpc/fn_my_timesheet",
    operation_id="workforce_my_timesheet",
    summary="Get my timesheet",
    response_model=MyTimesheetResponse,
    dependencies=[Depends(rpc_profile("wfo"))],
    **documented("workforce/my-timesheet"),
)
async def my_timesheet(
    request: Request,
    body: MyTimesheetRequest,
) -> Response:
    """
    Read one week of the signed-in employee's timesheet, with assigned projects.

    Requires: My Timesheet: Read.
    Reference: https://druthion-one-docs.netlify.app/apis/workforce/my-timesheet
    """
    # The logic is wfo.fn_my_timesheet: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "workforce/my-timesheet", body=body)


@router.post(
    "/rest/v1/rpc/fn_save_my_timesheet",
    operation_id="workforce_save_my_timesheet",
    summary="Save my timesheet",
    response_model=SaveMyTimesheetResponse,
    dependencies=[Depends(rpc_profile("wfo"))],
    **documented("workforce/save-my-timesheet"),
)
async def save_my_timesheet(
    request: Request,
    body: SaveMyTimesheetRequest,
) -> Response:
    """
    Save a week of time as a draft. You can keep editing it until it is submitted.

    Requires: My Timesheet: Update.
    Reference: https://druthion-one-docs.netlify.app/apis/workforce/save-my-timesheet
    """
    # The logic is wfo.fn_save_my_timesheet: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "workforce/save-my-timesheet", body=body)


@router.post(
    "/rest/v1/rpc/fn_team_timesheets",
    operation_id="workforce_team_timesheets",
    summary="Get my team's timesheets",
    response_model=list[TeamTimesheetsRow],
    dependencies=[Depends(rpc_profile("wfo"))],
    **documented("workforce/team-timesheets"),
)
async def team_timesheets(
    request: Request,
    body: TeamTimesheetsRequest,
) -> Response:
    """
    Read one week of timesheets from your direct reports.

    Requires: Team Timesheets: Read.
    Reference: https://druthion-one-docs.netlify.app/apis/workforce/team-timesheets
    """
    # The logic is wfo.fn_team_timesheets: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "workforce/team-timesheets", body=body)


@router.post(
    "/rest/v1/rpc/fn_pending_approvals",
    operation_id="workforce_pending_approvals",
    summary="Get my pending approvals",
    response_model=PendingApprovalsResponse,
    dependencies=[Depends(rpc_profile("wfo"))],
    **documented("workforce/pending-approvals"),
)
async def pending_approvals(
    request: Request,
) -> Response:
    """
    See the timesheets, leave requests and tasks waiting for your decision.

    Reference: https://druthion-one-docs.netlify.app/apis/workforce/pending-approvals
    """
    # The logic is wfo.fn_pending_approvals: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "workforce/pending-approvals")


@router.post(
    "/rest/v1/rpc/fn_my_leave_dashboard",
    operation_id="workforce_my_leave",
    summary="Get my leave",
    response_model=MyLeaveResponse,
    dependencies=[Depends(rpc_profile("wfo"))],
    **documented("workforce/my-leave"),
)
async def my_leave(
    request: Request,
) -> Response:
    """
    Read the signed-in employee's leave balances and request history.

    Requires: My Leave: Read.
    Reference: https://druthion-one-docs.netlify.app/apis/workforce/my-leave
    """
    # The logic is wfo.fn_my_leave_dashboard: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "workforce/my-leave")


@router.post(
    "/rest/v1/rpc/fn_wfo_team_leave_calendar",
    operation_id="workforce_team_leave_calendar",
    summary="Get the team leave calendar",
    response_model=list[TeamLeaveCalendarRow],
    dependencies=[Depends(rpc_profile("wfo"))],
    **documented("workforce/team-leave-calendar"),
)
async def team_leave_calendar(
    request: Request,
    body: TeamLeaveCalendarRequest,
) -> Response:
    """
    See approved leave for your team between two dates.

    Reference: https://druthion-one-docs.netlify.app/apis/workforce/team-leave-calendar
    """
    # The logic is wfo.fn_wfo_team_leave_calendar: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "workforce/team-leave-calendar", body=body)


@router.post(
    "/rest/v1/rpc/fn_start_employee_journey",
    operation_id="workforce_start_journey",
    summary="Start an onboarding or offboarding journey",
    response_model=StartJourneyResponse,
    dependencies=[Depends(rpc_profile("wfo"))],
    **documented("workforce/start-journey"),
)
async def start_journey(
    request: Request,
    body: StartJourneyRequest,
) -> Response:
    """
    Start a journey for an employee. Sending the same request ID again returns the existing journey.

    Requires: Onboarding or Offboarding: Create.
    Reference: https://druthion-one-docs.netlify.app/apis/workforce/start-journey
    """
    # The logic is wfo.fn_start_employee_journey: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "workforce/start-journey", body=body)


@router.post(
    "/rest/v1/rpc/fn_complete_lifecycle_task",
    operation_id="workforce_complete_task",
    summary="Complete a journey task",
    response_model=CompleteTaskResponse,
    dependencies=[Depends(rpc_profile("wfo"))],
    **documented("workforce/complete-task"),
)
async def complete_task(
    request: Request,
    body: CompleteTaskRequest,
) -> Response:
    """
    Mark an onboarding or offboarding task as done.

    Reference: https://druthion-one-docs.netlify.app/apis/workforce/complete-task
    """
    # The logic is wfo.fn_complete_lifecycle_task: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "workforce/complete-task", body=body)


@router.post(
    "/rest/v1/rpc/fn_decide_lifecycle_task_approval",
    operation_id="workforce_decide_task_approval",
    summary="Approve or reject a journey task",
    response_model=DecideTaskApprovalResponse,
    dependencies=[Depends(rpc_profile("wfo"))],
    **documented("workforce/decide-task-approval"),
)
async def decide_task_approval(
    request: Request,
    body: DecideTaskApprovalRequest,
) -> Response:
    """
    Record a decision on a task that is waiting for approval. A rejection needs a reason.

    Requires: Approve permission.
    Reference: https://druthion-one-docs.netlify.app/apis/workforce/decide-task-approval
    """
    # The logic is wfo.fn_decide_lifecycle_task_approval: called as the signed-in user, its answer returned unchanged.
    return await forward(request, "workforce/decide-task-approval", body=body)
