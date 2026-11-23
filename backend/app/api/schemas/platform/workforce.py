"""
Workforce Operations: request and response models for app/api/routes/platform/workforce.py.

Request models carry the parameter names, types and required flags the API reference
documents; a request is validated against them before anything is called. Response models
are the top level of the reference's sample response, with every field optional. They are
what /docs shows; the answer itself is passed back as the database or function returned it.
"""

from datetime import date
from typing import Any
from uuid import UUID

from pydantic import BaseModel, ConfigDict, Field


class MyProfileResponse(BaseModel):
    """Shape taken from the reference's sample response, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    organization: dict[str, Any] | None = None
    summary: dict[str, Any] | None = None
    employment: dict[str, Any] | None = None


class UpdateMyProfileRequest(BaseModel):
    """Body of POST /rest/v1/rpc/fn_update_my_profile. An unknown parameter is refused."""

    model_config = ConfigDict(extra="forbid")

    p_payload: dict[str, Any] = Field(..., description="Sections to change: employee, personal or contacts.")


class UpdateMyProfileResponse(BaseModel):
    """Shape taken from the reference's sample response, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    employee_id: str | None = None


class MyTimesheetRequest(BaseModel):
    """Body of POST /rest/v1/rpc/fn_my_timesheet. An unknown parameter is refused."""

    model_config = ConfigDict(extra="forbid")

    p_week_start: date = Field(..., description="The first day of the week, YYYY-MM-DD.", examples=["2026-11-09"])


class MyTimesheetResponse(BaseModel):
    """Shape taken from the reference's sample response, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    week_start: str | None = None
    timesheet: dict[str, Any] | None = None
    entries: list[dict[str, Any]] | None = None
    assigned_projects: list[Any] | None = None


class SaveMyTimesheetEntriesItem(BaseModel):
    """Shape taken from the reference's example; which fields are required is not documented."""

    model_config = ConfigDict(extra="allow")

    project_id: UUID | None = None
    row_kind: str | None = None
    work_date: date | None = None
    hours: int | None = None
    description: str | None = None
    is_billable: bool | None = None


class SaveMyTimesheetRequest(BaseModel):
    """Body of POST /rest/v1/rpc/fn_save_my_timesheet. An unknown parameter is refused."""

    model_config = ConfigDict(extra="forbid")

    p_week_start: date = Field(..., description="The first day of the week.", examples=["2026-11-09"])
    p_entries: list[SaveMyTimesheetEntriesItem] = Field(..., description="One row per project and day. row_kind is project, internal, leave, holiday, training, bench or other.")
    p_note: str | None = Field(..., description="A note for the week.")


class SaveMyTimesheetResponse(BaseModel):
    """Shape taken from the reference's sample response, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    timesheet_id: str | None = None
    status: str | None = None
    total_hours: int | None = None


class TeamTimesheetsRequest(BaseModel):
    """Body of POST /rest/v1/rpc/fn_team_timesheets. An unknown parameter is refused."""

    model_config = ConfigDict(extra="forbid")

    p_week_start: date = Field(..., description="The first day of the week.", examples=["2026-11-09"])
    p_status: str | None = Field(default=None, description="Only this status, for example submitted.", examples=["submitted"])


class TeamTimesheetsRow(BaseModel):
    """One row of the response. Shape taken from the reference's sample, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    timesheet_id: str | None = None
    employee_id: str | None = None
    employee_number: str | None = None
    first_name: str | None = None
    last_name: str | None = None
    week_start: str | None = None
    status: str | None = None
    total_hours: int | None = None
    can_approve: bool | None = None
    entries: list[Any] | None = None


class PendingApprovalsResponse(BaseModel):
    """Shape taken from the reference's sample response, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    timesheets: list[dict[str, Any]] | None = None
    leave_requests: list[dict[str, Any]] | None = None
    lifecycle_tasks: list[Any] | None = None


class MyLeaveResponse(BaseModel):
    """Shape taken from the reference's sample response, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    balances: list[dict[str, Any]] | None = None
    history: list[Any] | None = None


class TeamLeaveCalendarRequest(BaseModel):
    """Body of POST /rest/v1/rpc/fn_wfo_team_leave_calendar. An unknown parameter is refused."""

    model_config = ConfigDict(extra="forbid")

    p_start: date = Field(..., description="First date.", examples=["2026-11-01"])
    p_end: date = Field(..., description="Last date.", examples=["2026-11-30"])


class TeamLeaveCalendarRow(BaseModel):
    """One row of the response. Shape taken from the reference's sample, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    leave_request_id: str | None = None
    employee_id: str | None = None
    employee_name: str | None = None
    leave_type: str | None = None
    start_date: str | None = None
    end_date: str | None = None
    days: int | None = None
    status: str | None = None


class StartJourneyContext(BaseModel):
    """Shape taken from the reference's example; which fields are required is not documented."""

    model_config = ConfigDict(extra="allow")

    country_code: str | None = None
    worker_type: str | None = None
    planned_start_date: date | None = None
    is_urgent_revocation: bool | None = None


class StartJourneyRequest(BaseModel):
    """Body of POST /rest/v1/rpc/fn_start_employee_journey. An unknown parameter is refused."""

    model_config = ConfigDict(extra="forbid")

    p_employee_id: UUID = Field(..., description="The employee.", examples=["7c9e6679-7425-40de-944b-e07fc1f90ae7"])
    p_journey_type: str = Field(..., description="onboarding or offboarding.", examples=["onboarding"])
    p_client_request_id: UUID = Field(..., description="A new UUID for this attempt.", examples=["16fd2706-8baf-433b-82eb-8c7fada847da"])
    p_context: StartJourneyContext = Field(..., description="Country, worker type and dates.")


class StartJourneyResponse(BaseModel):
    """Shape taken from the reference's sample response, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    employee_process_id: str | None = None
    replayed: bool | None = None
    tasks_created: int | None = None


class CompleteTaskRequest(BaseModel):
    """Body of POST /rest/v1/rpc/fn_complete_lifecycle_task. An unknown parameter is refused."""

    model_config = ConfigDict(extra="forbid")

    p_lifecycle_task_id: UUID = Field(..., description="The task.", examples=["7c9e6679-7425-40de-944b-e07fc1f90ae7"])
    p_urgent_override_reason: str | None = Field(default=None, description="Required only when completing out of order for an urgent reason.")


class CompleteTaskResponse(BaseModel):
    """Shape taken from the reference's sample response, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    lifecycle_task_id: str | None = None
    status: str | None = None
    done: bool | None = None
    urgent_override: bool | None = None


class DecideTaskApprovalRequest(BaseModel):
    """Body of POST /rest/v1/rpc/fn_decide_lifecycle_task_approval. An unknown parameter is refused."""

    model_config = ConfigDict(extra="forbid")

    p_lifecycle_task_approval_id: UUID = Field(..., description="The approval.", examples=["7c9e6679-7425-40de-944b-e07fc1f90ae7"])
    p_decision: str = Field(..., description="approved or rejected.", examples=["approved"])
    p_reason: str | None = Field(..., description="Required when rejecting.")


class DecideTaskApprovalResponse(BaseModel):
    """Shape taken from the reference's sample response, for /docs. The real answer is passed back unchanged."""

    model_config = ConfigDict(extra="allow")

    lifecycle_task_approval_id: str | None = None
    approval_status: str | None = None
    replayed: bool | None = None
